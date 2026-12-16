# Starting an unchanged `main` inside a simulated host (Zig 0.17.1)

Answers DESIGN.md open question 3. Line numbers are Zig 0.17.1 `lib/std`. The findings were first made on 0.16.0 and
re-checked on 0.17.1; `std.process.Init` has the same shape in both.

## Short answer

It works. `std.process.Init` is a plain struct, and every field type is public and can be
built by hand. A driver can build one `Init` per host, with norn's per-host `Io`, its own
args, env and allocators, and call `app.main(init)` directly. We tried this with
`std.Io.Threaded` standing in for norn: two "hosts" ran the same unmodified `main` in one
process, each with its own args and env, and each got its own exit code. The same thing
works inside a `test` block with `std.testing.allocator`.

The `main` function itself is not the problem. The problem is the parts of std a program
reaches **globally** instead of through `init`: process exit, `std.debug.print`, `std.log`
and real threads (see the end of this document and `io-ops.md`).

## How 0.17 starts `main`

`std.process.Init` (`process.zig:31-58`):

| field | type | what start.zig puts there |
|---|---|---|
| `minimal.args` | `process.Args` = `{ vector }`, on Linux `[]const [*:0]const u8` | argv from the `_start` stack or libc `main` |
| `minimal.environ` | `process.Environ` = `{ block }`, raw `envp` on POSIX | envp |
| `arena` | `*std.heap.ArenaAllocator` (a pointer) | arena over `page_allocator` |
| `gpa` | `Allocator` | `DebugAllocator` in Debug, else `smp_allocator` / `c_allocator` |
| `io` | `Io` | a stack-local `std.Io.Threaded` (`start.zig:814`) |
| `environ_map` | `*process.Environ.Map` | parsed from envp with `gpa` |
| `preopens` | `process.Preopens` | `void` map except on WASI |

`start.zig` `callMain` (`start.zig:786-838`) supports these `main` forms: `main()`,
`main(Init.Minimal)` and `main(Init)`. The return type can be `void`, `!void`,
`noreturn`, `u8` or `!u8`. `wrapMain` (`start.zig:840-865`) turns an error into a
`std.log.err`, an error return trace and exit code 1. The result then goes to
`std.process.exit` (`start.zig:681`).

There is **no hook** to replace the `Io` or `gpa` that start.zig creates. `std.Options`
(`std.zig:121-235`) has no such option. This does not matter for norn, because norn
never goes through `start.zig` for the program under test: it calls `main` itself.

## Proposed driver (inside norn, sketch)

```zig
fn runHostMain(host: *Host, comptime main: anytype) u8 {
    var arena: std.heap.ArenaAllocator = .init(host.gpa);
    defer arena.deinit();
    const init: std.process.Init = .{
        .minimal = .{ .args = .{ .vector = host.argv }, .environ = host.environ_block },
        .arena = &arena,
        .gpa = host.gpa,
        .io = host.io(), // norn's Io for this host
        .environ_map = &host.environ_map,
        .preopens = .empty,
    };
    return exitCode(main(init)); // same rules as start.zig wrapMain
}
```

- Pick the call form at comptime from `@typeInfo(@TypeOf(main)).@"fn".params`, as
  start.zig does, so all three `main` forms work.
- Build `environ` from the host's env with `Environ.Map.createPosixBlock`
  (`process/Environ.zig:381`), so code that reads the raw block sees the same values as
  `environ_map`.
- `gpa` per host: a `DebugAllocator` (leak checking per host, reported when the host
  exits or crashes) or a norn allocator that can inject `OutOfMemory` as a fault (later).
  Allocator addresses must not affect behaviour; that is the program's responsibility.
- `Args.Vector` is `[]const u16` on Windows. norn targets Linux/macOS first, so this is
  fine for now.
- The run starts as a fiber (`world.spawn(host, ...)`), so `main` can block on any `Io`
  op. Its return value becomes the host's exit status in the trace. `world.restart`
  calls the same function again on the surviving disk.
- The app is imported as a module (`@import("app")`), so its `pub fn main` is just a
  function. Any `std_options` declared in the app's root file are **ignored**, since
  root is norn's runner or the test runner. This is worth documenting for users.

The sketch is based on a driver that was compiled and run during M0 on 0.16.0 and 0.17.1, with
`std.Io.Threaded` standing in for norn's `Io`.

## Under `zig build test`

`std.testing.io` is `std.testing.io_instance.io()`, a `Threaded` (`testing.zig:23-24`).
The test runner recreates it and `testing.allocator` for **every test**
(`compiler/test_runner.zig:126-130, 275-279`), and leaks fail the test. norn needs nothing
global: each `norn.run(...)` creates its own `World` and per-host `Io` values inside the
test. The program under test never sees `std.testing.io`.

## What escapes `init` (needs a decision)

| What | Where | Effect inside norn | Proposed handling |
|---|---|---|---|
| `std.process.exit`, `fatal`, `abort`, `cleanExit` | `process.zig:648, 698, 808, 865` | Real `exit_group`: kills the whole simulation, all hosts | Document as forbidden in simulated code. Cannot be intercepted without a linker trick. `cleanExit` only exits in non-debug builds. |
| `std.debug.print`, `std.log` default, panics, stack traces | all use `std.Options.debug_io` (`std.zig:228`) | Real stderr. Harmless for determinism, but not attributed to a host | norn's runner root sets `std_options.logFn` to tag log lines with the current host/step and route them into the trace. `debug.print` stays real stderr (useful for debugging norn itself). |
| `Dir.cwd()` | `AT.FDCWD` unless root sets `std_options_cwd` (`Io/Dir.zig:88`) | Fine | norn treats `AT.FDCWD` as "this host's cwd". No override needed. |
| `File.stdin/stdout/stderr()` | fds 0/1/2 (`Io/File.zig:91-123`) | Fine: all writes go through `io` | norn maps fds 0/1/2 per host. |
| `std.Thread.spawn` (and `getCpuCount`, `getCurrentId`) | not `Io` | Real threads: breaks determinism | Forbidden in simulated code. Detect where possible (see `io-ops.md`). |

Note: the `std_options_*` root declarations are global, not per host. Anything that has to
be per host must go through `Io`.
