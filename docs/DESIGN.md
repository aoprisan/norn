# norn: design and API sketch

This is a sketch. The `std.Io` vtable in Zig 0.17 is the source of truth: read
`lib/std/Io.zig`, `lib/std/Io/Threaded.zig` and `lib/std/Io/Evented.zig` before writing
code, and adjust the names below to match.

## 1. Core rule: determinism

Given the same seed, the same program and the same norn version, a run produces the
same **trace hash**. Everything that could vary is owned by norn:

| Source of variation       | Owned by                                         |
|---------------------------|--------------------------------------------------|
| Task scheduling order     | `Scheduler` (single OS thread, seeded PRNG picks the next runnable task) |
| Time (`now`, `sleep`, timeouts) | `Clock` (virtual nanoseconds, jumps to next timer) |
| Randomness / entropy      | seeded PRNG behind `Io.random` / `Io.randomSecure` |
| Network                   | `Net` (virtual hosts, links, fault model)         |
| Files                     | `Disk` (per-host in-memory filesystem, fault model) |
| Mutex / condition / queue | implemented on top of `Scheduler`                 |
| DNS                       | static table in `World` config                    |

Rules:

- norn never makes a real syscall on behalf of the program under test.
- An unsupported `Io` operation calls `norn.unsupported("op name")`, which panics with the
  seed and step. No fallback to real I/O.
- No `HashMap` iteration order, pointer addresses or thread ids may affect scheduling.
- Every run records a trace (step, virtual time, host, task, event). The trace hash is
  checked by the self-test: same seed twice must give the same hash.

## 2. Architecture

```
            +-------------------------- World (seed, config) ---------------------------+
            |                                                                           |
 program -> |  norn.Io (implements std.Io vtable)                                       |
 code       |     |          |             |               |                            |
            |  Scheduler   Clock          Net             Disk          Trace           |
            |  (fibers,    (virtual ns,   (hosts, links,  (per-host fs,  (events, hash, |
            |   run queue,  timer heap)    fault model)    fault model)   replay)       |
            |   PRNG)                                                                   |
            +---------------------------------------------------------------------------+
                                      ^
                          Runner: many seeds, swarm faults, shrink, report
```

### Tasks and fibers (open decision #1)

`async`/`concurrent` must suspend and resume many tasks on one OS thread, so norn needs
stackful fibers. Options:

1. Own small context switch (x86_64 + aarch64 assembly, about 100 lines each). Full control.
2. Reuse what `std.Io.Evented` uses internally in 0.17, if it is reachable and stable.
3. Depend on zio's coroutine core (`lalinsky/zio`).

Default plan: option 1, guarded by a tiny interface, so 2 or 3 can replace it later.
M0 confirmed this; see `docs/fibers.md` (vendor `std/Io/fiber.zig`'s switch, with a fix for
a ReleaseFast miscompile in 0.17.1).
Stack size per task is configurable; stack overflow guard pages in debug builds.

`concurrent()` never returns `error.ConcurrencyUnavailable` under norn: concurrency is
simulated, not real. (Config flag can force that error, to test fallback paths.)

### Scheduler

- Run queue of runnable tasks. At each step, the PRNG picks one (not FIFO): this is what
  explores interleavings.
- When no task is runnable, the clock advances to the earliest timer / network delivery /
  disk completion.
- When nothing is runnable and no events are pending: deadlock. Report it with the list
  of blocked tasks and what each waits on.
- Step limit and virtual-time limit per run, to catch livelocks.

### Clock

- `u64` virtual nanoseconds, starts at a seeded offset (catches code that assumes t=0).
- Optional clock skew per host (M6, `Config.clock_skew`): each host's clocks get an
  offset and a rate error up to ±200ppm, and its real clock is stepped by up to ±100ms
  every 10 to 60s, as NTP does. Monotonic clocks never go back; a sleep measured on the
  host's own clock is never short. A real-clock deadline is converted when the wait
  starts, so a step during the wait does not move it (Linux would).
- Monotonic and wall-clock views both derived from it.

### Net

- Virtual hosts with names and addresses. Listen, connect, accept, read, write, close.
- Per-link fault model: latency distribution, reorder probability (for datagrams), drop,
  connection reset, partition (bidirectional or one-way), short reads/writes, slow peer.
- Streams keep TCP semantics (in-order, no duplication) unless the fault model breaks the
  connection.
- Later: UDP, TLS passthrough (real `std.crypto.tls` over a simulated stream works for free).

As built in M3 (`src/Net.zig`; the `std.Io` ops are in `src/World.zig`):

- Host `i` (in `Config.hosts` order) is `10.0.x.y` with `x.y = i + 1`; `127.0.0.1` and
  `0.0.0.0` are the host itself. Lookup resolves host names (case-insensitive),
  `localhost` and IPv4 literals; IPv6 is unsupported for now.
- One-way latency between two hosts: a per-world base of 50-500µs plus up to half of it
  per segment; loopback 2-10µs. A connect costs one round trip.
- Per direction, a connection is an in-order queue of segments. Unread plus in-flight
  bytes are capped at 64KiB; a writer beyond that blocks (backpressure).
- A partition or a down receiver holds segments; they are retransmitted with backoff
  (200ms doubling to 3s). After 15s the sender's side fails with `ConnectionTimedOut`;
  the receiver is not told, as in TCP without keepalive. A SYN into a partition is
  retried (1s doubling) until the connect timeout, or 15s: `error.Timeout`.
- A crash drops the host's connections silently. Once the host is back, a segment for a
  connection it lost is answered with a reset. Closing with unread data sends a reset
  (as Linux does); otherwise the peer reads end-of-stream after the data.
- Faults with `.swarm` (each on for about half the seeds): reset, short write, segment
  split (short reads), latency spike, and "weather": one host cut off from all others
  for 10ms-2s at a time. `heal` stops all of it.
  Weather and the scenario's partitions are independent: a link is open only when
  neither cuts it.
- Blocking: a socket op that cannot complete waits on its host's network futex word,
  which the model bumps on every change. `Io.Batch` and `operateTimeout` use the same
  wait, with a deadline.

### Disk

- Per-host in-memory filesystem: dirs, files, hard links, rename, fsync, flock, per-host
  cwd (`src/Disk.zig`; the `std.Io` ops are in `src/World.zig`).
- Model of what survives a crash (as built in M2): each node has a current state and a
  durable state, plus a log of changes since its last fsync. fsync of a file makes its
  data durable; fsync of a directory makes its entries durable. A crash keeps, per node,
  the durable state plus a random prefix of its log; the last write kept may be torn at
  a 512-byte sector boundary. So: a file and its directory entry need separate fsyncs; a
  rename inside one directory is atomic, a rename across directories is not; writes to
  one file persist in order. This is the strict POSIX reading (ext4 and others are often
  kinder), chosen because it is what portable code may rely on. Rename atomicity is
  fixed by this rule rather than configurable; revisit if a target needs otherwise.
- A failed fsync drops the pending changes for good (Linux "fsyncgate"): they stay
  visible, but a later fsync does not write them and a crash loses them.
- Latency: every disk op is a scheduling point; data ops take 0-20µs, metadata ops
  0-50µs, fsync 0.1-2ms of virtual time. A change is applied before the wait and fsync
  takes effect after it, so a crash during an op sees it pending.
- Faults with `.swarm` (each on for about half the seeds): write error, short write, read
  error, short read, bit flip on read (the copy, not the disk), fsync error,
  `NoSpaceLeft`, slow disk (latency x2-x20). Not yet: shuffled `dirRead` order.
- `world.crash(host)` kills all tasks of a host where they are (no unwinding), drops its
  handles and locks, and applies the crash model to its disk;
  `world.restart(host, entry, args)` starts it again on the surviving disk.

### Trace and replay

- Each event: step, virtual time, host, task id, kind, small payload.
- Stored in a ring buffer; full trace written to file only with `--trace`.
- Trace hash (e.g. `std.hash.Wyhash`) over all events, printed at the end of each run.

As built in M4:

- Events print as one line each, with names decoded: `1653 t=18.237s c1 task=2 net write
  conn=4 bytes=7`. The report and the `--trace` file use the same format.
- `Config.trace_out` streams every event to a writer while the world runs. It only
  observes: a traced run has the same trace hash as an untraced one (tested).
- The report adds the seed's swarm fault mix and the total event count.
- Runner (`zig build sim`): `--seeds N`, `--random` (random first seed, printed),
  `--seed X` or `NORN_SEED=X`, `--faults swarm`, `--self-test`, `--expect-failure`,
  `--keep-going` (list every failing seed), `--verbose`, `--trace PATH`. With many seeds,
  `--trace` re-runs the first failing seed with the trace on and checks that it fails
  with the same trace hash: every traced failure is also a replay check. Exit status 0
  pass, 1 a seed failed, 2 bad arguments.
- `norn.run` takes `RunOptions.environ` (e.g. `std.testing.environ`); when it has
  `NORN_SEED`, only that seed runs.

## 3. Public API sketch

```zig
const Duration = std.Io.Duration;   // { nanoseconds: i96 }; .fromSeconds(i64) etc.
const Timestamp = std.Io.Timestamp; // { nanoseconds: i96 }

pub const Config = struct {
    seed: u64 = 0,                 // 0 = runner picks one (see note below), always printed
    hosts: []const []const u8,
    faults: Faults = .none,         // .none, .swarm, or explicit Faults.Custom
    max_steps: u64 = 50_000_000,
    max_virtual_time: Duration = .fromSeconds(3600),
    stack_size: usize = 256 * 1024,
    trace: TraceMode = .ring,
    trace_out: ?*std.Io.Writer = null, // M4: every event as a text line, as it happens
    clock_skew: bool = false,          // M6: per-host clock offset, drift and steps
    fault_kinds: FaultKinds = .full,   // M6: swarm kinds kept after the draw (shrinking)
};

pub const FaultKind = enum { disk_write_error, ..., net_drop, net_duplicate }; // M6
pub const FaultKinds = std.EnumSet(FaultKind);

pub const World = struct {
    pub fn init(gpa: std.mem.Allocator, config: Config) !*World;
    pub fn deinit(w: *World) void;

    /// The std.Io for a host. Give this to the code under test.
    pub fn io(w: *World, host: []const u8) std.Io;

    pub fn spawn(w: *World, host: []const u8, comptime f: anytype, args: anytype) !void;
    pub fn runFor(w: *World, d: Duration) !void;
    pub fn runUntil(w: *World, cond: anytype, timeout: Duration) !void;

    // Faults you trigger yourself, in addition to the random fault model
    pub fn partition(w: *World, a: []const []const u8, b: []const []const u8) PartitionError!void; // { UnknownHost }
    pub fn crash(w: *World, host: []const u8) CrashError!void;   // { UnknownHost, HostDown }
    pub fn restart(w: *World, host: []const u8, comptime f: anytype, args: anytype) RestartError!void; // { OutOfMemory, UnknownHost, HostUp }
    pub fn heal(w: *World) void;    // stop all faults (for liveness checks)
    pub fn unpartition(w: *World, a: []const []const u8, b: []const []const u8) PartitionError!void;
    // 0.2: removes only the cuts between a and b; other cuts and every fault stay

    // An unchanged `main` as a process on a host (0.1.0). `main` may take nothing,
    // `std.process.Init.Minimal` or `std.process.Init`, and return void, !void,
    // noreturn, u8 or !u8, as start.zig accepts.
    pub fn spawnMain(w: *World, host: []const u8, comptime main: anytype, opts: MainOptions) SpawnMainError!void;
    // { OutOfMemory, UnknownHost, HostDown, MainRunning }
    pub fn restartMain(w: *World, host: []const u8, comptime main: anytype, opts: MainOptions) RestartError!void;
    pub fn exitCode(w: *World, host: []const u8) ?u8; // null while running, after a crash, or never started

    pub fn now(w: *World) Timestamp;    // virtual time; there is no `Instant` in 0.17
    pub fn seed(w: *World) u64;
    pub fn traceHash(w: *World) u64;    // equal hashes = equal runs
    pub fn writeReport(w: *World, out: *std.Io.Writer) !void; // seed, step, time, tasks, last events
    pub fn activeFaults(w: *const World) FaultKinds; // M6: kinds in this seed's swarm mix
};

pub const MainOptions = struct {
    args: []const []const u8 = &.{},  // argv; empty means { host name }
    env: []const EnvVar = &.{},       // the whole environment: nothing is inherited
    on_error: OnError = .fail,        // .fail: the run fails (TaskFailed); .exit: "error: Name" on stderr, exit 1
    on_leak: OnLeak = .fail,          // 0.2: init.gpa memory still allocated when main returns
    pub const EnvVar = struct { name: []const u8, value: []const u8 };
    pub const OnError = enum { fail, exit };
    pub const OnLeak = enum { fail, warn, ignore }; // fail: TaskFailed (MemoryLeak); warn: a line on real stderr
};

/// 0.2: a `std.Options.logFn`. Inside a simulated task, the line goes to that host's
/// stderr and into the trace (a `log` event); elsewhere, to `std.log.defaultLog`.
pub fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void;
// 0.2: src/test_runner.zig, a test runner for `zig build test` that installs logFn:
//   .test_runner = .{ .path = norn_dep.path("src/test_runner.zig"), .mode = .simple }

pub const RunOptions = struct {
    gpa: std.mem.Allocator,         // required: no global allocator
    seeds: Seeds = .{},             // .{ .first = default_seed, .count = 1 }
    hosts: []const []const u8,
    // plus faults, max_steps, max_virtual_time, stack_size, trace, as in Config
    environ: ?std.process.Environ = null, // M4: NORN_SEED=X runs only seed X
};

/// Run a scenario for many seeds. On failure: print seed, step, time, replay command.
pub fn run(opts: RunOptions, comptime scenario: fn (*World) anyerror!void) RunError!void;
// RunError: { ScenarioFailed, OutOfMemory, TooManyHosts, DuplicateHost, InvalidNornSeed }
```

Notes on the sketch, checked against Zig 0.17.1 (M0):

- M1 implemented `init`, `deinit`, `io`, `spawn`, `runFor`, `runUntil`, `now`, `seed`,
  plus `traceHash` and `writeReport` (added: tests and the runner need them).
  M2 added `crash` and `restart`, M3 `partition` and `heal`.
- `partition(a, b)` cuts every host in `a` from every host in `b`, both ways; cuts add
  up. `unpartition(a, b)` (0.2) removes those cuts again and nothing else: other cuts,
  swarm weather and faults stay. One-way partitions are not built yet. `heal` removes every cut and turns every
  random fault off, disk and network, for the rest of the run.
- `crash` and `restart` are called from the scenario. While a host is down, `spawn` on
  it returns `error.HostDown`, but `io(host)` still works from the scenario, to inspect
  or prepare its disk. File ops called from the scenario never wait and never fault.
- `runFor(d)` succeeds if every task finishes or blocks forever before `d`: an idle
  system is fine. `runUntil(cond, timeout)` returns `error.Deadlock` if nothing can run
  and `cond` is false, `error.Timeout` if `timeout` passes first. `cond` is a function
  taking nothing or `*World`.
- Each error set is precise: `InitError`, `SpawnError` (`OutOfMemory`, `UnknownHost`,
  `HostDown`), `RunError` (`TaskFailed`, `Deadlock`, `Timeout`, `StepLimitExceeded`,
  `TimeLimitExceeded`), `CrashError`, `RestartError`, `PartitionError`.
- Logs and panics need the root file, which a library does not own. `norn.logFn` is a
  `std.Options.logFn`; norn's runner (`zig build sim`) and its test runner
  (`src/test_runner.zig`, for consumers' `zig build test`) install it. Panics need no
  root: std's `defaultPanic` ends in `abort`, which raises SIGABRT, and a handler norn
  installs the first time a world runs prints the seed after std's trace. It only reads
  world state and writes to fd 2, so it changes nothing the simulation sees.
- `TraceMode` is `.hash` (hash only) or `.ring` (hash plus the last 256 events for the
  report).

- Time types are `std.Io.Duration` and `std.Io.Timestamp` (both `i96` nanoseconds).
  `std.Io.Clock` has five clocks (`real`, `awake`, `boot`, `cpu_process`, `cpu_thread`);
  norn derives all of them from virtual time. There is no `Instant` type.
- `World.io(host)` returning `std.Io` matches 0.17: `Io` is a `{ userdata, vtable }`
  value, passed by value. norn needs one `userdata` per host so ops know their host.
- `seed = 0`: 0.17 has no global `getenv`. A library can only read `NORN_SEED` from an
  `Environ` it is given: `std.testing.environ` under `zig build test`, or
  `init.environ_map` in the `sim` runner's `main`. So `run`/`RunOptions` should take the
  environment explicitly (or the seed source), rather than norn reading it globally.
  A random seed needs real entropy: take it from the runner's real `Io`
  (`io.randomSecure`), outside the simulation.
  Built in M4 this way: `RunOptions.environ`; the runner's `--random` draws from its
  real `Io` and prints the seed. `seed = 0` in `Config` still means `default_seed`, so
  a run never starts from an unprinted seed.
- `spawn`/`restart` take `comptime f` + `args`, like `Io.async`. To run an unchanged
  program, use `spawnMain(host, app.main, .{ .args = ..., .env = ... })` (0.1.0): norn
  builds the `std.process.Init` (args, environ block and map, gpa, arena, the host's
  `io`) and calls `main` in a task. Everything the process starts (`io.async`,
  `io.concurrent`, groups), opens (files, sockets) and allocates through `init.gpa` or
  `init.arena` belongs to it. When `main` returns, its other tasks stop, its handles
  close, its memory is freed and an `exit` event with the code goes into the trace.
  One `main` per host at a time. Memory still allocated from `init.gpa` when `main`
  returns is a leak: by default the run fails (`on_leak`), like `std.testing.allocator`;
  the arena, argv and environment are not counted. `crash` ends the process without an exit code;
  `restartMain` starts it again on the surviving disk. See `docs/main-entry.md` for
  what escapes `init`.
- Programs that start their own tasks do it with `io.async` / `io.concurrent` /
  `Group`; those become fibers of the calling host automatically. `World.spawn` is only
  for the scenario.
- `concurrent()` and `Group.concurrent()` can return `error.ConcurrencyUnavailable` by
  contract; norn does not return it unless the config asks (section 2).

### Swarm testing

With `.faults = .swarm`, each seed also draws its own fault mix: some seeds have no
network faults but heavy disk faults, some only partitions, and so on. This finds more
bugs than one fixed mix (technique from Groce et al., "Swarm Testing", ISSTA 2012).

### Shrinking (M6)

On the first failure with swarm faults or clock skew, the runner turns off one fault
kind at a time (and the skew), keeping each change under which the seed still fails
the same way: the same error, and for a failed task the same task error. It repeats
until nothing more can go and prints the result, and the replay command carries it as
`--fault-kinds A,B`. Masking happens after the draw, so the kinds that stay keep their
rates; the run is still a different run (fewer random draws), with the same failure.
Not done: lower fault rates, shorter runs.

## 4. Milestones

| M  | Content                                                         | Done when | Status |
|----|-----------------------------------------------------------------|-----------|--------|
| M0 | Read 0.17 `std.Io`; list every vtable op; decide fiber option    | `docs/io-ops.md` lists each op as: simulate / unsupported / later | done (2026-12-16): `docs/io-ops.md`, `docs/fibers.md`, `docs/main-entry.md` |
| M1 | Fibers + scheduler + clock; `async`, `await`, `sleep`, mutex, queue | Self-test: 1000 seeds, same seed gives same trace hash | done (2026-12-16): `zig build sim -- --self-test --seeds 1000` passes, same digest in Debug, ReleaseSafe, ReleaseFast |
| M2 | Disk model + crash/restart                                      | Demo: a naive "write then rename" log loses data under crash, norn finds it | done (2026-12-16): `zig build sim -- --workload log --buggy` fails on the first seed with `AckedRecordLost`; the correct version passes 1000 seeds, with and without swarm faults |
| M3 | Net model (TCP-like streams) + partitions                       | Demo: echo server + client, faults injected, replay works | done (2026-12-16): `zig build sim -- --workload echo` runs clients through a partition and a server crash on every seed (1000 pass, also with swarm faults); `--buggy` fails on the first seed and the printed `--seed` command replays it |
| M4 | Runner: many seeds, swarm, report, replay command, `--trace`    | `zig build sim -- --seeds N` and `--seed X` | done (2026-12-16): both work for every workload, plus `NORN_SEED`, `--random`, `--keep-going`, `--trace PATH` (full decoded trace, re-run of the first failure checked against its hash); `norn.run` honours `NORN_SEED` |
| M5 | Launch demo: small replicated KV store with a real bug found by norn | Blog post draft + recorded run | done (2026-12-16): `examples/kv` (Raft, runs for real too); `zig build demo -- --buggy` finds the stale-read bug (leader serves reads locally, as etcd and Consul did in 2014) on the 4th seed; correct version passes 1000 seeds with and without swarm faults; `docs/blog-draft.md`, `docs/demo-run.md` |
| M6 | Shrinking, macOS, UDP, per-host clock skew                      | After launch | done (2026-12-16): `--clock-skew`; datagram sockets (`bind`, `send`, `receive`); the runner shrinks a failure to the fault kinds it needs (`--fault-kinds`, `--no-shrink`); builds for aarch64-macos and x86_64-macos (aarch64-macos runs in CI since 2026-12-22, same digests; x86_64-macos only compiles); three aarch64 fiber bugs found and fixed under qemu, where all tests pass in every mode and digests match x86_64. All M1–M5 digests unchanged |
| 0.1 | Usable from bifrost: package, unchanged `main`, an HTTP server on `std.http` | A separate project depends on norn; `spawnMain` public; workload `http` passes, finds its planted bug, replays | done (2026-12-16): consumer project with `.path` and `zig fetch --save`; `spawnMain`/`restartMain`/`exitCode`; `zig build sim -- --workload http` (1000 seeds pass, also under swarm faults and clock skew); `--buggy` (apply before recording the idempotency key) fails on the 2nd seed with `DoubleApply`. No new `Io` op was needed. All earlier digests unchanged |
| 0.2 | Diagnostics for bifrost: partial heal, leaks, logs, panics | Each has a test; a consumer gets them through the dependency | done (2026-12-16): `World.unpartition`; `MainOptions.on_leak` (default: fail); `norn.logFn` + `src/test_runner.zig`, logs in the trace and in the report's per-host stderr tail; the seed printed after a panic (`zig build panic-check`). `http` uses `unpartition` and logs; bank/log/echo/kv digests unchanged |

## 5. Open questions

1. ~~Fibers: own switch vs `std.Io.Evented` internals vs zio.~~ Answered in M0:
   own switch vendored from `std.Io.fiber`. See `docs/fibers.md`.
2. Which `std.Io` ops in 0.17 reach the OS outside the vtable (e.g. direct `std.posix`
   calls in some std code)? Those break determinism and must be listed in the docs.
   Answered in M0: `docs/io-ops.md`, last section.
3. How to handle `std.process.Init` ("juicy main") so a program's `main` can be started
   unchanged inside a simulated host. Answered in M0: `docs/main-entry.md` (call
   `main` with a hand-built `Init`). Still open: the public API for per-host args/env.
4. Name check: is `norn` free on GitHub, Codeberg, Zigistry?
