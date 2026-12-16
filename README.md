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

> Status: M1-M6 are done: scheduler and virtual time, disk with crash and restart,
> TCP-like network with partitions, UDP, per-host clock skew, the runner with
> shrinking, and the launch demo below. Tested on Linux x86_64 and aarch64 (under qemu, same digests);
> macOS builds but is untested at runtime. See [docs/DESIGN.md](docs/DESIGN.md) for the plan and API sketch.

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

[docs/demo-run.md](docs/demo-run.md) is a recorded run, with the trace of the moment the
stale read happens. [docs/blog-draft.md](docs/blog-draft.md) is the launch post draft.

## Non-goals

- Not a mocking library. You don't script return values; you describe a world and its faults.
- Not a fuzzer for input bytes (use Zig's built-in fuzzer for that; the two combine well).
- No real I/O ever escapes the simulation. An operation norn does not model is a loud panic,
  never a silent passthrough to the OS.

## Requirements

- Zig 0.17.x
- Linux x86_64 / aarch64 first; macOS next.

## License

MIT
