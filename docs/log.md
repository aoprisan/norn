# norn: work log

One entry per milestone or notable decision: date, what was done, what was hard, open questions.

## 2026-12-16: project set up

- Skeleton created: README, CLAUDE.md, KICKOFF.md, justfile, docs/DESIGN.md.
- Next: M0 (std.Io survey, fiber decision, main-entry notes).

## 2026-12-16: M0, std.Io survey

What:

- Retargeted the project from Zig 0.16 to **0.17.1** (latest release) partway through M0,
  at the owner's request. Version pins updated in `justfile`, `build.zig.zon`, README,
  CLAUDE.md, KICKOFF.md and DESIGN.md. The survey was first done on 0.16.0 and then
  redone against 0.17.1; all line references in the docs are 0.17.1.
- `build.zig`: library module `norn`, `test` step, placeholder `sim` and `demo`
  executables (print "not implemented"). `src/root.zig` has `norn.unsupported`.
  0.17 build API change hit on the way: `b.args` is gone, use `run.addPassthruArgs()`.
- `docs/io-ops.md`: all 106 vtable ops classified (74 simulate, 23 later,
  9 unsupported), plus the list of std code that bypasses `std.Io`.
- `docs/fibers.md`: fiber options compared, with a recommendation.
- `docs/main-entry.md`: an unchanged `main(std.process.Init)` can be called by norn with
  a hand-built `Init`; tested with `std.Io.Threaded` standing in for norn.
- DESIGN.md section 3 corrected (`Instant` does not exist, time types, env/seed access,
  `Io.random`/`randomSecure` exist).

What was hard / surprising:

- The vtable moved between 0.16.0 (109 ops) and 0.17.1 (106 ops): socket read/write/send
  went into `operate`, the `*Path` process variants went away, `inheritParentDir/File`
  appeared. The API is still moving; expect to re-check on every Zig release.
- `std.Options.debug_io` is a process-global real `Io` used by `std.debug.print`,
  `std.log` and panics. It can be overridden from the root module only, not per host.
- `std.process.exit` / `fatal` cannot be intercepted; they end the whole simulation.
- Zig is not in the container image: installed from PyPI (`ziglang==0.17.1`), and
  `just` from PyPI (`rust-just`).

- Fibers: `std.Io.fiber` is usable standalone, but its x86_64 switch segfaults in
  ReleaseFast (a register is both a tied operand and a clobber). Found by testing every
  optimize mode; norn's CI must do the same.

Open questions (for the owner):

1. Per-host `main` args/env: what the public API looks like (`spawn` options vs a
   `World.spawnMain(host, app.main, .{ .args, .env })`).
2. `std.log` routing: should norn's runner override `std_options.logFn` so log lines go
   into the trace with host/step/virtual time?
3. Per-host allocator: plain `DebugAllocator` per host, or a norn allocator with
   `OutOfMemory` fault injection (and fixed-base addresses)?
4. Enforcement of forbidden calls (`std.Thread.spawn`, raw `posix`/`linux`, `exit`):
   documentation only, or an optional seccomp filter in the `sim` runner later?
5. Report the `std.Io.fiber` clobber bug upstream?
6. Name check (DESIGN.md open question 4) is still open.

## 2026-12-16: M1, fibers, scheduler, clock

What:

- `src/fiber.zig`: stackful fibers for x86_64 and aarch64 Linux. The context switch is
  vendored from `std/Io/fiber.zig` with its clobber bug fixed. Stacks are mmap'd with a
  guard page and reused from a pool.
- `src/World.zig`: one seeded scheduler for all hosts. A PRNG picks the next runnable
  task. When nothing can run, virtual time jumps to the next timer. Implemented ops:
  `async`, `concurrent`, `await`, `cancel`, `Group` ops, cancel protection, `recancel`,
  futex wait/wake (so `Io.Mutex`, `Condition`, `Event`, `Queue`, `Select` work
  unchanged), `sleep`, `now` on all five clocks, `random`, stdio writes captured per
  host. Ops that are not simulated go through `norn.unsupported`.
  `maybeYield` preempts at spawn, wake, cancel checks and I/O, so interleavings vary
  by seed.
- `src/Prng.zig` (own xoshiro256**, so hashes do not change with Zig's std) and
  `src/Trace.zig` (Wyhash over every scheduling event plus a 256-event ring for reports).
- `norn.run`, `World.traceHash`, `World.writeReport`. DESIGN.md section 3 is updated.
- `zig build sim`: a bank workload (3 hosts, queue, mutex, group, timeouts, auditor).
  `--self-test --seeds 1000` passes in about 2s, with the same digest in all optimize
  modes. `--buggy` drops the lock mid-transfer; norn finds it on the first seed and
  `--seed` replays the same step.
- 27 unit tests; every feature has a 200-seeds-twice determinism test. `just ci` now runs
  the tests in Debug, ReleaseSafe and ReleaseFast.

What was hard:

- The std fiber switch: in ReleaseFast, a register listed as both a tied operand and a
  clobber gets reused, and the program segfaults. Removing the clobber fixes it on both
  architectures. (An attempted "same fix" for riscv was wrong, because x1 there is
  `ra`. norn does not carry riscv.)
- Cancelation of `Group.await`. When a cancel woke the awaiter, the last member could
  finish before the awaiter ran. That woke it a second time, and it then read the freed
  group. Now a cancel delivered to a group awaiter is handled in place: the members are
  canceled, and the awaiter stays blocked until the group drains. There is a regression
  test with members finishing in the same instant as the cancel.
- Matching the real backends' semantics, not the doc comments: `groupAwait` returns
  `error.Canceled` after canceling the members (as `Threaded` does). `Group.token` must
  be null once the members are gone, because the wrapper asserts it.
- Output: `File.Writer` on stdio probes positional writes and seeks. These must return
  `error.Unseekable`, not panic.

Open questions (for the owner), adding to the M0 list:

7. Panics in code under test end the process without the seed. To print the seed, the
   test binary's root would need `pub const panic = norn.panic` (an opt-in hook). Add it?
8. `RunOptions.gpa` is required, because there is no global allocator. Fine?
9. `Faults.swarm` is accepted but has nothing to inject until M2/M3.
