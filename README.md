# norn

**Deterministic simulation testing for any Zig 0.17 program.**

Since Zig 0.16, I/O is an interface: code that does I/O takes an `std.Io`, the same way
code that allocates takes an `std.mem.Allocator`. `norn` is an implementation of
`std.Io` that does no real I/O. It runs your program inside a simulated universe:

- **one thread, seeded scheduler**: every `async`, `concurrent`, `await`, mutex and
  queue operation is ordered by a seeded PRNG, so one seed always means one execution;
- **virtual time**: `sleep` and timeouts complete instantly; the clock jumps to the next event;
- **simulated network**: hosts, streams, latency, reordering, partitions, resets, short reads;
- **simulated disk**: torn writes, lost unsynced data, bit flips, full disk, slow fsync.

When a run fails, norn prints the seed. The same seed replays the same failure,
step for step, on any machine.

```
$ zig build sim -- --workload echo --seeds 1000 --buggy
seed 0x9e3779b97f4a7c15 FAIL: error.ClientsStuck: 71/200 records delivered, 83 reconnects; c1 cut off at 894ms for 9962ms, srv down at 1386ms for 627ms
seed 0x9e3779b97f4a7c15, step 2512, t=2m10.856s virtual
  task 2 (root) on c1: blocked, waiting: net
  ...
last 256 of 9054 events:
      ...
      2512 t=2m9.16s c1 task=2 block on net
      2512 t=2m10.856s - clock
replay: zig build sim -- --workload echo --seed 0x9e3779b97f4a7c15 --buggy --trace trace-0x9e3779b97f4a7c15.log
```

The runner takes `--seeds N` (or `--random` for a fresh first seed), `--seed X` (or
`NORN_SEED=X`), `--faults swarm`, `--clock-skew`, `--fault-kinds A,B`, `--no-shrink`,
`--self-test`, `--keep-going`, `--verbose` and `--trace PATH`; `norn-sim --help` lists
them. When a seed fails under swarm faults or clock skew, the runner shrinks it: it
turns fault kinds off one at a time while the seed still fails the same way, and prints
the fault kinds the failure needs in the replay command. In tests, `norn.run` reads `NORN_SEED`
from the environment you pass it, so `NORN_SEED=0x... zig build test` replays a seed.

> Status: 0.2.0. M1-M6 are done: scheduler and virtual time, disk with crash and restart,
> TCP-like network with partitions, UDP, per-host clock skew, the runner with
> shrinking, and the launch demo below. `World.spawnMain` runs an unchanged `main`, and
> the `http` workload runs a `std.http` server and clients inside norn. Tested on Linux x86_64 and aarch64
> and on macOS aarch64 (same digests); macOS x86_64 builds but is untested at runtime. See [docs/DESIGN.md](docs/DESIGN.md) for the plan and API sketch.

## Use it in your project

norn is a regular Zig package. Fetch it (pin a release tag or a commit):

```
zig fetch --save git+https://github.com/aoprisan/norn#v0.2.0
```

That adds an entry like this to your `build.zig.zon`:

```zig
.dependencies = .{
    .norn = .{
        .url = "git+https://github.com/aoprisan/norn#v0.2.0",
        .hash = "norn-0.2.0-...", // filled in by zig fetch
    },
},
```

Wire the module into your tests in `build.zig`:

```zig
const norn_dep = b.dependency("norn", .{ .target = target, .optimize = optimize });
const sim_tests = b.addTest(.{
    .root_module = b.createModule(.{
        .root_source_file = b.path("src/sim_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "norn", .module = norn_dep.module("norn") }},
    }),
    // Optional, recommended: see "Logs" below.
    .test_runner = .{ .path = norn_dep.path("src/test_runner.zig"), .mode = .simple },
});
b.step("test", "Run tests").dependOn(&b.addRunArtifact(sim_tests).step);
```

A minimal test, `src/sim_test.zig`:

```zig
const std = @import("std");
const norn = @import("norn");

fn server(io: std.Io) !void {
    try io.sleep(.fromMilliseconds(10), .awake);
}

fn scenario(w: *norn.World) !void {
    try w.spawn("a", server, .{w.io("a")});
    try w.runFor(.fromSeconds(1));
}

test "a scenario runs under norn" {
    try norn.run(.{
        .gpa = std.testing.allocator,
        .hosts = &.{"a"},
        .seeds = .{ .count = 200 },
        .environ = std.testing.environ, // lets NORN_SEED=0x... pick one seed
    }, scenario);
}
```

`norn.run` runs the scenario once per seed and, on a failure, prints the seed and how to
replay it: `NORN_SEED=0x... zig build test`. (Zig caches a passing test run but never a
failed one, so the replay runs again.)

### Logs

`std.log` goes wherever the root file's `std_options.logFn` says, and under
`zig build test` the root file is the test runner. std's runner prints every line to
the real stderr and fails any test that logs at `.err`, which code under injected
faults does on purpose. norn's runner (`src/test_runner.zig`, wired above) installs
`norn.logFn` instead: a line logged by simulated code goes to its host's stderr, into the
trace as a `log` event, and into the failure report, which ends with the last lines each
host logged. Outside a simulation it behaves like std's runner. In a sim binary of your
own, set `pub const std_options: std.Options = .{ .logFn = norn.logFn };`.

### Panics

A panic in code under test ends the process. norn adds two lines after std's panic
message and stack trace, from a SIGABRT handler, so it works under any test runner:

```
norn: the panic above happened in seed 0x0000000000001234, step 2, t=5ms virtual, task 1 on host cl
norn: replay it with NORN_SEED=0x0000000000001234 (norn.run) or --seed 0x0000000000001234 (sim runner)
```

### Partitions

`partition(a, b)` cuts hosts apart, `unpartition(a, b)` removes just those cuts, and
`heal()` removes every cut and turns every fault off for the rest of the run (to check
liveness). A nemesis that cuts and restores links on its own schedule uses
`unpartition`, so swarm faults keep running.

### Run an unchanged `main`

`World.spawnMain` starts a program's `main` as the process of a host, with an
`std.process.Init` that norn builds: your args and environment, the host's `Io`, and a
`gpa` and `arena` that are freed when the process ends.

```zig
const app = @import("my_app"); // the app's root file, imported as a module

fn scenario(w: *norn.World) !void {
    try w.spawnMain("srv", app.main, .{
        .args = &.{ "my_app", "--port", "8080" },
        .env = &.{.{ .name = "LOG", .value = "debug" }},
    });
    try w.runFor(.fromSeconds(30));
    try w.crash("srv");
    try w.restartMain("srv", app.main, .{}); // same disk, new process
    try w.runFor(.fromSeconds(30));
    // w.exitCode("srv") is the code main returned, or null while it runs
}
```

Every form start.zig accepts works: `main()`, `main(Init.Minimal)` or `main(Init)`,
returning void, `!void`, `noreturn`, `u8` or `!u8`. The exit code goes into the trace.
An error from `main` fails the run; pass `.on_error = .exit` to get start.zig's
behaviour instead (`error: Name` on the host's stderr, exit code 1). Memory still
allocated from `init.gpa` when `main` returns fails the run too, like
`std.testing.allocator` (`.on_leak = .warn` or `.ignore` to relax it; the arena does not
count). When `main` returns,
the tasks it started stop and the files and sockets it left open close, as when a real
process exits.

Some things escape `init` and norn cannot catch them: `std.process.exit` (and `fatal`,
`abort`) ends the whole test process, `std.Thread.spawn` starts real threads,
`std.debug.print` writes to the real stderr (and `std.log` too, unless `norn.logFn` is
installed, see "Logs"), and the app's
`std_options` are ignored, since the root file is the test runner, not the app.
[docs/main-entry.md](docs/main-entry.md) has the details.

## A web framework tested this way

[bifrost](https://github.com/aoprisan/bifrost) (an HTTP server framework in Zig) runs its
whole server and its clients under norn in its test suite. On top of it,
[galdr](https://github.com/aoprisan/galdr) builds norn into every app:
`<app> sim scenario.json` runs the app's own Roc code, bifrost's server and retrying
clients through cuts, swarm faults and server kills, with no Zig to write. `just stack` in
galdr tests the three checkouts against each other, so run it after changing what norn
exports.

## Why

The idea is not new: FoundationDB, TigerBeetle (VOPR) and Antithesis showed that
deterministic simulation finds bugs that ordinary tests never reach. Until now this
needed the whole program to be written around a custom I/O layer from day one.

Since Zig 0.16 the I/O layer *is* the interface every library already accepts. If your
program takes its `Io` from `main` and passes it down, norn can test it without code changes.

## Quick look

```zig
const std = @import("std");
const norn = @import("norn");
const app = @import("my_app");

test "kv server survives partitions" {
    try norn.run(.{
        .gpa = std.testing.allocator,
        .seeds = .{ .count = 1000 },
        .faults = .swarm, // random fault mix per seed
        .hosts = &.{ "server", "client-a", "client-b" },
    }, struct {
        fn scenario(world: *norn.World) !void {
            try world.spawn("server", app.serve, .{});
            try world.spawn("client-a", app.workload, .{ "server", 500 });
            try world.spawn("client-b", app.workload, .{ "server", 500 });
            try world.runFor(.fromSeconds(60));
            world.heal(); // stop faults, check liveness
            try world.runUntil(app.allAcked, .fromSeconds(30));
        }
    }.scenario);
}
```

## Demo: a Raft key-value store

[`examples/kv/kv.zig`](examples/kv/kv.zig) is a small replicated key-value store (Raft,
about 800 lines, imports only `std`). `zig build kv -- serve 0` runs it for real.
`zig build demo` runs it in norn: three nodes, three clients, a nemesis that cuts nodes
off and crashes them, and a check of every read.

```
zig build demo -- --seeds 1000                 # passes
zig build demo -- --seeds 1000 --faults swarm  # passes, under random disk and network faults
zig build demo -- --seeds 1000 --buggy         # leader serves reads locally: StaleRead, 4th seed
zig build demo -- --seeds 1000 --bug no-fsync  # state never fsynced: nodes cannot restart
```

`zig build sim -- --workload http` runs an HTTP/1.1 order service, written with
`std.http.Server` and `std.http.Client` and started with `spawnMain`, through
partitions; `--buggy` records an idempotency key after applying the order, and norn
finds the double apply on the second seed.

[docs/demo-run.md](docs/demo-run.md) is a recorded run, with the trace of the moment the
stale read happens. [docs/blog-draft.md](docs/blog-draft.md) is the launch post draft.

## Non-goals

- Not a mocking library. You don't script return values; you describe a world and its faults.
- Not a fuzzer for input bytes (use Zig's built-in fuzzer for that; the two combine well).
- No real I/O ever escapes the simulation. An operation norn does not model is a loud panic,
  never a silent passthrough to the OS.
- Not for C code that does its own I/O. norn sees only `std.Io`. A C library (SQLite,
  libcurl, ...) makes its own syscalls, which go to the real OS: not simulated, not
  deterministic, not crashed with the host. Use an in-memory database in simulation, or
  route the library's file access through `std.Io` (for SQLite, a VFS on `std.Io.File`).
  [docs/main-entry.md](docs/main-entry.md#c-code) sketches it.

## Requirements

- Zig 0.17.x
- Linux x86_64 or aarch64, or macOS aarch64. macOS x86_64 compiles but has not been run.

## License

MIT, see [LICENSE](LICENSE).
