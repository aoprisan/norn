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

## The driver: `World.spawnMain` (0.1.0)

The sketch from M0 is now public API (`src/World.zig`, "Processes"):

```zig
try w.spawnMain("srv", app.main, .{
    .args = &.{ "app", "--port", "8080" },   // empty: { host name }
    .env = &.{.{ .name = "K", .value = "v" }}, // the whole environment
    .on_error = .fail,                         // or .exit
});
try w.restartMain("srv", app.main, .{});       // after w.crash("srv")
const code: ?u8 = w.exitCode("srv");
```

- **Main forms.** The call form is picked at comptime from the parameter type, as in
  `callMain` (`start.zig:786`): `main()`, `main(Init.Minimal)`, `main(Init)`. The return
  type is turned into an exit code as in `wrapMain` (`start.zig:840`): void is 0, u8 is
  itself, noreturn never exits. An error fails the run with `error.TaskFailed` (the
  default, `.on_error = .fail`, so a test sees it), or with `.on_error = .exit` writes
  `error: Name` to the host's stderr and exits 1, like start.zig without the error return
  trace.
- **`Init` fields.** `minimal.args.vector` is a null-terminated argv built from
  `opts.args`. `minimal.environ.block` is made with `Environ.Map.createPosixBlock`
  (`process/Environ.zig:381`) from the same map that is passed as `environ_map`, so both
  views agree. Nothing from the real process environment is inherited. `io` is the
  host's `Io`. `preopens` is `.empty`.
- **Memory.** `gpa` is a per-process allocator over the world's allocator that tracks
  every live block; `arena` is an `ArenaAllocator` over it. When the process ends
  (return, crash, or `World.deinit`) everything still allocated is freed, so a program
  that leaks, as programs that exit often do, does not leak into the next seed or fail
  `std.testing.allocator`. What is left in `init.gpa` (not the arena) when `main`
  returns is reported as a leak, in counts and bytes, never addresses: by default the run
  fails with task error `MemoryLeak`; `.on_leak = .warn` prints a line on the real
  stderr, `.ignore` only records it. Every leak is a `leak` event in the trace, and the
  report names the host. A crash checks nothing: the process was killed.
- **Ownership.** Tasks inherit the process of the task that creates them (`io.async`,
  `io.concurrent`, groups, `Select`). Files, directories and sockets belong to the
  process of the task that opened them. Tasks started with `World.spawn`, and handles
  opened from the scenario, belong to no process.
- **Exit.** When `main` returns, its other tasks stop where they are (stacks dropped,
  no unwinding, as with `exit`), its open handles close (peers see their streams end,
  listeners stop accepting), its memory is freed, and an `exit` event with the code is
  recorded in the trace (`<host> task=N exit code=C` in `--trace` output).
- **Crash.** `crash` ends the process with the host: no exit code (`exitCode` is null).
  `restartMain` brings the host back and starts `main` again on the surviving disk.
- **One main per host.** `spawnMain` on a host whose main still runs returns
  `error.MainRunning`. After it returned, the host can start another one.
- **Std options.** The app is imported as a module (`@import("app")`), so its `pub fn
  main` is just a function. Any `std_options` declared in the app's root file are
  **ignored**: root is the test runner (or your sim binary), not the app.
- `Args.Vector` is `[]const u16` on Windows; `spawnMain` is a compile error there.

## Under `zig build test`

`std.testing.io` is `std.testing.io_instance.io()`, a `Threaded` (`testing.zig:23-24`).
The test runner recreates it and `testing.allocator` for **every test**
(`compiler/test_runner.zig:126-130, 275-279`), and leaks fail the test. norn needs nothing
global: each `norn.run(...)` creates its own `World` and per-host `Io` values inside the
test. The program under test never sees `std.testing.io`.

## What escapes `init`

A program inside norn must reach the outside only through `init` (and the `Io` it
carries). These parts of std are reached globally instead, so norn cannot see them:

| What | Where | Effect inside norn | What to do |
|---|---|---|---|
| `std.process.exit`, `fatal`, `abort`, `cleanExit` | `process.zig:648, 698, 808, 865` | Real `exit_group`: kills the whole test process, all hosts and all seeds | Return from `main` instead (with a `u8` code). Cannot be intercepted without a linker trick. `cleanExit` only exits in non-debug builds. |
| `std.Thread.spawn` (and `getCpuCount`, `getCurrentId`, `Thread.Pool`) | not `Io` | Real threads run outside the scheduler: breaks determinism, and their `Io` calls race with the scheduler's state | Use `io.async`, `io.concurrent` or `Io.Group`. |
| `std.log` | `std_options.logFn` of the root file | With std's default: real stderr, not attributed to a host; under `zig build test`, std's runner fails any test that logged at `.err` | Install `norn.logFn` (norn's test runner does): lines from simulated code go to their host's stderr, the trace and the report. |
| `std.debug.print`, panics, stack traces | `std.Options.debug_io` (`std.zig:228`) | Real stderr, not attributed to a host. A panic ends the process | Fine for debugging. After a panic, norn prints the seed, step, task and host (SIGABRT handler, any root). |
| `std_options` of the app | root file declarations | Ignored: the root file is the test runner or the sim binary | Set options in the root of the test or sim binary if needed. They apply to every host. |
| C code (libc calls, SQLite, any linked C library) | the library's own syscalls | Invisible to norn: real files, real sockets, real time, real threads | See "C code" below. |
| `Dir.cwd()` | `AT.FDCWD` unless root sets `std_options_cwd` (`Io/Dir.zig:88`) | Fine | norn treats `AT.FDCWD` as this host's cwd. |
| `File.stdin/stdout/stderr()` | fds 0/1/2 (`Io/File.zig:91-123`) | Fine: all writes go through `io` | norn maps fds 0/1/2 per host. |

Note: the `std_options_*` root declarations are global, not per host. Anything that has to
be per host must go through `Io`.

## C code

norn simulates `std.Io`. C libraries do not use it: SQLite, libcurl, OpenSSL's socket
BIOs and anything else linked through `@cImport` call libc, which makes its own
syscalls. norn never sees those calls, so they hit the real disk and network, read the
real clock and may start real threads. Nothing breaks loudly; the simulation is just no
longer deterministic, and faults and crashes do not reach that state. A crash in norn
does not roll back a real SQLite file.

Pure computation in C (a parser, a hash, a codec) is fine: it does no I/O.

Workarounds for a C database:

1. **In memory.** Open SQLite with `":memory:"` (or `SQLITE_OMIT_*` builds without file
   I/O). The data is part of the process and dies with it, which matches `crash`. Good
   enough when the test is about the code around the database, not durability.
2. **A VFS that goes through `std.Io` files.** SQLite routes every file operation through
   a `sqlite3_vfs`. A Zig VFS can implement it with `std.Io.File` and `std.Io.Dir` on
   the host's `Io`, so norn's disk model (torn writes, lost unsynced data, crash) applies
   to the database file. Sketch only, not built:

   ```zig
   // xOpen   -> Dir.cwd().openFile(io, ...) / createFile(io, ...) on the host
   // xRead   -> file.readPositional(io, ...)   short read: zero-fill, SQLITE_IOERR_SHORT_READ
   // xWrite  -> file.writePositional(io, ...)
   // xSync   -> file.sync(io)                  the only point where data survives a crash
   // xTruncate, xFileSize -> file.setLength / file.stat
   // xLock / xUnlock      -> file.lock(io, ...) (one process per host, so shared/exclusive is enough)
   // xSleep, xCurrentTime -> io.sleep, Io.Clock.real.now(io)
   // xRandomness          -> io.random
   ```

   The `Io` has to reach the VFS callbacks: store it in the `sqlite3_file` subclass at
   `xOpen` time, from a pointer registered with the VFS (`pAppData`). SQLite's own
   threads must stay off (`SQLITE_THREADSAFE=0`), and its WAL shared memory (`xShmMap`)
   is easiest to avoid with `journal_mode=DELETE` or `locking_mode=EXCLUSIVE`.
