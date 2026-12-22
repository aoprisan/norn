# Changelog

All notable changes to norn. Versions follow [semver](https://semver.org); until 1.0,
minor versions may change the public API (DESIGN.md section 3).

## 0.2.0 (2026-12-22)

- `World.unpartition(a, b)`: removes the cuts between `a` and `b` and nothing else.
  Unlike `heal`, swarm faults keep running. The `http` workload's nemesis uses it.
- Leak reports for `spawnMain`: memory left in `init.gpa` when `main` returns fails the
  run (`MainOptions.on_leak = .fail`, the default), or warns (`.warn`), or is only
  recorded (`.ignore`). A `leak` trace event either way; the report names the host.
- `norn.logFn` and a test runner, `src/test_runner.zig`: `std.log` from simulated code
  goes to its host's stderr, the trace (`log` events) and the failure report, and an
  `.err` line under injected faults no longer fails the test. The sim runner installs it.
- Failure reports end with the last lines each host wrote to stderr.
- A panic in code under test is followed by the seed, step, task, host and a replay
  hint, under any test runner.

- macOS on aarch64 is tested: CI runs the suite there, and on aarch64 Linux, with the same
  digests as x86_64 Linux. macOS on x86_64 is only compiled.
- Fixed: a partition made while swarm weather already cut the same link was dropped, so
  it ended with the weather. Partitions and weather are now independent. This changes
  the swarm trace hashes of scenarios that call `partition`: seeds recorded on 0.1.0
  may replay differently.

## 0.1.0 (2026-12-16)

First release, for Zig 0.17.1.

### Simulation

- `World`: hosts, a seeded scheduler on one thread (stackful fibers, x86_64 and
  aarch64), virtual time, a trace with a hash per run.
- `std.Io` operations simulated: tasks (`async`, `concurrent`, groups, select,
  cancelation), futex-based sync (`Mutex`, `Condition`, `Event`, `Queue`, `Semaphore`),
  clocks and sleeps, randomness, stdio per host, files and directories, TCP-like
  streams, UDP datagrams, name lookup. Everything else panics through
  `norn.unsupported`; see `docs/io-ops.md`.
- Disk: crash and restart with a strict POSIX crash model (unsynced data can be lost).
- Network: latency, backpressure, partitions, resets, timeouts; datagram loss,
  duplication and reordering.
- Faults: `.swarm` draws a fault mix per seed; `Config.fault_kinds` masks it.
- Per-host clock skew (`Config.clock_skew`).

### Programs

- `World.spawnMain(host, app.main, .{ .args, .env, .on_error })` runs an unchanged
  `main` as a host's process, with an `std.process.Init` built by norn. Every main form
  start.zig accepts works. `World.restartMain` starts it again after a crash;
  `World.exitCode` reads the exit code, which is also recorded in the trace (a new
  `exit` event). Tasks, handles and memory of the process go with it when `main`
  returns.
- Workload `http` (`zig build sim -- --workload http`): an HTTP/1.1 order service on
  `std.http.Server` and `std.http.Client`, started with `spawnMain`, with idempotent
  retries through partitions, swarm faults and clock skew, and a planted bug for
  `--buggy`. It runs on the existing `Io` ops; it found two bugs in std 0.17.1's
  `std.http.Client` (see `docs/log.md`).
- Documented what escapes `init` (process exit, real threads, `std.debug.print`, the
  app's `std_options`) and that C code doing its own I/O is not simulated
  (`docs/main-entry.md`).

### Running

- `norn.run` for tests, with `NORN_SEED` replay.
- `zig build sim`: the runner, with many seeds, swarm faults, readable reports,
  replay commands, `--trace`, and shrinking a failure to the fault kinds it needs.
- `examples/kv`: a Raft key-value store, run for real or under norn (`zig build demo`).
