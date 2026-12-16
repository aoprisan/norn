# Changelog

All notable changes to norn. Versions follow [semver](https://semver.org); until 1.0,
minor versions may change the public API (DESIGN.md section 3).

## 0.1.0 (unreleased)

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
