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

## 2026-12-16: M2, disk model, crash and restart

What:

- `src/Disk.zig`: a per-host in-memory file system with a crash model. Each node keeps a
  current state, a durable state and a log of changes since its last fsync. A crash keeps
  the durable state plus a random prefix of each log, with the last write possibly torn
  at a sector boundary. Then it collects unreachable nodes, as fsck would. The rules
  that follow are spelled out and tested in that file:
  - a file and its directory entry need separate fsyncs;
  - a rename is atomic within one directory, not across two;
  - writes to one file persist in order;
  - a failed fsync loses its changes for good.
- `src/World.zig`: the 36 file and directory ops (every M2 row of `io-ops.md`, plus
  `dirHardLink`).
  - fd tables are per host and reuse the lowest free slot.
  - flock is built on the existing futex wait.
  - Streaming and positional I/O work, so `File.Reader`/`File.Writer` work too.
  - `File.Atomic` works, done the same way as `Threaded` without `O_TMPFILE`.
  - Each host has its own cwd.
  - Disk latency is in virtual time.
  - `.swarm` adds disk faults: errors, short reads and writes, bit flips, fsync errors,
    a full disk, a slow disk.
- `World.crash` / `World.restart`: tasks of the host stop without unwinding, its handles
  and locks go away, the disk keeps what the model allows.
- The M2 demo is `zig build sim -- --workload log`: a log replaced by write + rename on
  every append, crashed at a seed-dependent time, and checked after restart. With
  `--buggy` (no fsyncs) norn finds `AckedRecordLost` on the first seed. The correct
  version passes 1000 seeds twice, with and without swarm faults.
  - The bank workload moved to `src/sim/bank.zig` unchanged; its digest is the same as
    in M1.
  - `--expect-failure` lets CI check that the planted bugs are still found.
- Tests: 44 in all. The M2 ones run plain `std.Io.Dir`/`File` code; the shared
  determinism helper moved to `src/test_harness.zig`. Two of the tests show that half a
  fix (fsync only the file, or only the directory) is still caught.

What was hard:

- Choosing the crash model. A single global journal would be closer to ext4, but it
  makes per-directory fsync meaningless and hides real portability bugs. Per-node logs
  are simple, strict and still produce only states a real POSIX file system can
  produce. One exception needed fsck-like repair: a directory moved between two
  directories can come back with two names, and the second one is dropped.
- fsyncgate. If fsync made the current state durable, a failed fsync followed by a
  successful one would quietly persist the lost data. fsync replays the log instead, so
  dropped changes never reach the durable state.
- The fd table moves when it grows. A task blocked in flock must look its handle up
  again after every wake, not hold a pointer.
- A latent M1 use-after-free, found by reading the code while writing `crash`. A timer
  left behind by a canceled sleep kept a pointer to its task after the task was freed.
  The scheduler then read the freed task to decide the timer was stale. It never caused
  a failure, but crash frees tasks in bulk and would have made it likely. Destroying a
  task now removes its timers.
- Keeping M1 hashes stable: new trace kinds go at the end of the enum, and fault and
  crash randomness comes from a new stream drawn after everything M1 drew.

Open questions (for the owner), adding to the list:

10. The crash model is strict POSIX (directory fsync needed even for a new file). Should
    a host be able to opt into ext4-like leniency, to match a known production setup?
11. Crashes are only explicit (`world.crash`). Should `.swarm` also crash hosts at random
    times, with a registered restart entry point? That needs an API for "what restart
    runs", probably with the per-host `main` question (1).
12. No disk size limit yet: `NoSpaceLeft` only comes from swarm faults. Add a per-host
    capacity to `Config`?

## 2026-12-16: M3, network model and partitions

What:

- `src/Net.zig`: TCP-like streams between hosts.
  - Each direction of a connection is an in-order segment queue. One-way latency is
    50-500µs per world, plus jitter.
  - A 64KiB window gives writers backpressure.
  - Partitions and down hosts hold segments. Retransmission backs off from 200ms to
    3s, and the sender gives up after 15s with `ConnectionTimedOut`.
  - A crashed host's connections die silently; after it restarts, it answers them
    with a reset.
  - Closing with unread data resets the connection, as on Linux.
  - Swarm adds resets, short writes, split segments, latency spikes and "weather"
    (one host cut off for a while).
- `World.zig`:
  - The std ops: listen, accept, connect, socketpair, close, shutdown, lookup, and
    `operate` for `net_read`/`net_write`.
  - The three `Batch` ops, so `operateTimeout` works.
  - Sockets share the fd table with files.
  - A blocked socket op waits on a per-host futex word that the model bumps on every
    change.
  - `world.partition(a, b)` and `world.heal()` are new.
- The M3 demo is `zig build sim -- --workload echo`.
  - Two clients stream 100 numbered records each to a server. The server passes them
    in order to a sink and acks each one.
  - Every seed cuts one client off for 1-25s and crashes the server once.
  - The check: the sink gets every record exactly once and in order, and all clients
    finish after the heal.
  - `--buggy` resumes after the last record *written*, not the last *acknowledged*.
    norn finds it on the first seed (`ClientsStuck`), and the printed `--seed` command
    replays it byte for byte, in Debug and in ReleaseFast.
  - The correct version passes 1000 seeds twice, with and without swarm faults.
- Tests: 52 in all. The 9 new ones run plain `std.Io.net` code:
  - echo larger than the window;
  - refused, unknown name, unreachable, address in use;
  - a short partition only delays, a long one times out;
  - crash and restart give a reset;
  - socketpair plus `operateTimeout`;
  - swarm determinism, and a check that swarm faults bite on some seeds and not others.
- The bank and log digests are unchanged.

What was hard:

- norn found a bug in the demo's "correct" client, under swarm faults.
  - The server crashed after it received every record the client had written, but
    before it acked them. The client, with nothing left to send, waited for acks
    forever: a half-open connection, the textbook TCP-without-keepalive case.
  - The fix is an ack timeout through `operateTimeout`. Without swarm it never showed
    in 1000 seeds.
- Quiescence and weather. Swarm weather is a recurring event, so a world with only
  weather pending would never count as deadlocked. Deadlock detection ignores weather
  events, and time still advances to them while anything else is live.
- No lost wakeups. A socket op reads the host's futex word before trying, and only
  sleeps if the word is unchanged. A delivery between the try and the sleep therefore
  cannot be missed.
- Batch semantics. std's `Batch` has `submitted`, `pending` and `completed` lists.
  norn keeps ops that would block on `submitted` and never uses `pending`, so cancel
  has nothing to stop. `batch.userdata` must stay null, which std asserts.
- 0.17 error sets differ from memory. `NetWrite.Error` has no `BrokenPipe`, and a
  connect timeout is `error.Timeout`, not `ConnectionTimedOut`.

Open questions (for the owner), adding to the list:

13. One-way partitions (A hears B, B does not hear A) are not built yet. Add them, or
    wait for a workload that needs them?
14. There is no keepalive model. Should a socket option, or a norn config, let
    connections notice a dead peer without traffic?
15. Lookup never fails and takes no time. Add lookup faults (NXDOMAIN, slow resolver)
    to swarm?

## 2026-12-16: M4, runner, report, replay, --trace

What:

- Readable events. Each trace event prints as one line with host names and decoded
  details, e.g. `1653 t=18.237s c1 task=2 net write conn=4 bytes=7`. The failure
  report and the trace file share the format. The report also shows the seed's swarm
  fault mix and the total event count.
- `Config.trace_out`: every event is streamed to a writer as it is recorded. It only
  observes: a test checks, over 200 seeds with swarm faults, that the text is identical
  run to run and that the trace hash equals that of an untraced run.
- Runner (`zig build sim`):
  - `--seed X` and `NORN_SEED=X` run one seed. `--random` draws a fresh first seed from
    the real `Io` and prints it.
  - `--keep-going` lists every failing seed; `--verbose` prints a line per seed.
  - `--trace PATH` writes the full trace. With many seeds, the first failing seed is
    run again with the trace on, and its hash must match the first run.
  - CI's `find-bugs` uses `--trace`, so every planted bug it finds is also replayed.
  - Exit status: 0 pass, 1 a seed failed, 2 bad arguments. A closed stdout (piping
    into `head`) is no longer an error trace.
- `norn.run` takes `RunOptions.environ` (e.g. `std.testing.environ`). With `NORN_SEED`
  set, only that seed runs, so `NORN_SEED=0x... zig build test` replays a failure.
  A malformed value is `error.InvalidNornSeed`.
- `just replay SEED WORKLOAD [FLAGS]` writes `trace-SEED.log`.
- Tests: 56 in all; the 4 new ones are in `src/runner_tests.zig`. All digests are
  unchanged from M3.

What was hard:

- Keeping the trace sink outside the simulation. It runs inside `Trace.record`, on
  whatever fiber stack is current, and may allocate. That is fine as long as it never
  feeds anything back: no PRNG draws, no scheduling. The hash-equality test is there
  to keep it that way.
- Decoding packed event arguments. A net event packs op, connection and byte count
  into 8, 32 and 24 bits, so a single read or write over 16MiB shows a clipped count.
  It is display only; the hash covers the packed value.
- The trace shows std's own tasks. `HostName.connect` does its lookup in a task it
  starts, so the lookup event is not on the caller's task. This is correct, but
  surprising at first read.
- 0.17 has no global environment, so `norn.run` reads `NORN_SEED` only from an
  `Environ` it is handed. The test builds a POSIX environment block by hand and skips
  on other systems.

Open questions (for the owner), adding to the list:

16. A traced 20-second echo run is about 6,400 lines. Long runs may want filters
    (`--trace-host`, a time window), or a binary format with a viewer. Worth doing
    before M5?
17. Should local runs default to `--random` (new seeds every time, printed), with CI
    keeping fixed seeds? Today both start from the same default seed.

## 2026-12-16: M5, launch demo: a Raft key-value store

What:

- `examples/kv/kv.zig`: a replicated key-value store, about 800 lines, importing only
  `std`.
  - Raft: randomized elections, log replication with the consistency check, and commit
    by majority for current-term entries.
  - Durable state: write, fsync, rename, fsync the directory, plus a CRC32. Reads that
    fail the checksum are retried, and state read back is fsynced again before use.
  - Duplicate detection per client and sequence number.
  - All of a node's tasks sit in one `Io.Group`, so stopping a node stops them all.
  - `examples/kv/main.zig` runs the same code for real: `zig build kv -- serve 0..2`,
    `put`, `get`. Recorded on localhost, including failover after killing a node.
- `src/sim/kvstore.zig`, workload `kv`, which is the default of `zig build demo`.
  - Three nodes, two writer clients and one reader client.
  - A seeded nemesis isolates or crashes one node at a time for 15s, then heals.
  - Every read is checked against single-writer register bounds (`StaleRead`,
    `ReadOfUnwrittenValue`). Then liveness (`ClientsStuck`) and a final read of every
    key (`LostWrite`).
  - Each node incarnation gets its own arena, because a crash does not run `defer`s.
  - The host task restarts a node that stops on a disk error, like a service manager.
- The bugs, chosen with `--bug NAME` (a new runner flag; `--buggy` means
  `stale-reads`):
  - `stale-reads`: the leader answers reads locally, as etcd and Consul did in 2014.
    Found on the 4th seed; 25 of 200 seeds fail.
  - `no-fsync`: 57 of 200 seeds fail. Torn state files make nodes refuse to start, so
    the cluster loses its majority.
- The correct store passes 1000 seeds (each run twice, hashes equal), and 1000 seeds
  with swarm faults. The replay of the stale-read seed has the same trace hash in Debug,
  ReleaseSafe and ReleaseFast.
- `docs/blog-draft.md` (the launch post draft, with TODOs for links) and
  `docs/demo-run.md` (the recorded run: commands, outputs, a trace excerpt).
- CI runs the kv workload in `determinism-all`, `sim`, `find-bugs` (both bugs, traced)
  and `swarm`. `zig fmt` now covers `examples/`.

What was hard:

- norn found a real bug in the store before the planted ones mattered: a swallowed
  cancelation.
  - `Io.Writer` reports a cancel during a socket write as `error.WriteFailed`. The
    sender closed its connection and went back to waiting on its queue.
  - A cancelation is delivered once, so the task waited forever, and so did
    `group.cancel` in the node that was stopping after a disk error.
  - It showed up on 1 seed in 200 under swarm faults. The report pointed straight at
    it: the node's root task was "waiting: group" and one member was "waiting: futex"
    after a `net close`.
- Fidelity gap, found by running the store for real: 0.17.1's `Io.Threaded` panics with
  "TODO implement netConnectIpPosix with timeout". norn simulated connect timeouts that
  the real `Io` does not support yet. The store now connects without a timeout.
- Under swarm, the store must survive everything except real bugs.
  - Bit flips needed the checksum and a retried read.
  - A failed directory fsync after a rename needed "fsync what you recovered".
    Otherwise a node could act on a rename that a later crash takes back.
  - A node stopped by `NoSpaceLeft` needed the supervisor loop.
- The runner wrote stdout with `File.writer`, which uses positional writes. Redirected
  to a file, the output of one command overwrote the next. Now `writerStreaming`. This
  was found while recording the demo.
- The nemesis uses `world.heal()` between faults, because there is no way to undo one
  partition. With `--faults swarm`, that also stops the random faults at the first
  heal, after a few seconds.

Open questions (for the owner), adding to the list:

18. Should norn reject, or warn on, `Io` features the real 0.17 `Io` lacks (connect
    timeouts)? Otherwise code passes under norn and panics in production.
19. The nemesis needs to remove one partition without ending swarm faults. Add
    `world.unpartition(a, b)` (or make `heal` take what to heal) to section 3?
20. The blog draft needs owner decisions: links (Jepsen posts, repository), the name
    under which it is published, and whether to show the ReadIndex fix as well.

## 2026-12-16: M6, clock skew, UDP, shrinking, macOS

What:

- Per-host clock skew, opt-in with `Config.clock_skew` (`--clock-skew` in the runner).
  - Each host gets a monotonic offset, a real-clock offset up to ±1s, and a rate error
    up to ±200ppm. Its real clock is also stepped by up to ±100ms every 10 to 60s,
    sometimes backwards.
  - Sleeps, futex waits, batch and connect timeouts are measured on the host's own
    clock and converted back to virtual time exactly, so a sleep is never short.
  - The step schedule is a pure function of virtual time, applied lazily when a clock is
    read. The report prints each host's offset, rate and steps.
- UDP: `netBindIp`, `operate(.net_send)`, `operate(.net_receive)` (also many messages
  per call, `peek`, truncation).
  - One latency per datagram, so bursts arrive out of order even without faults.
  - A datagram is dropped when it arrives on a cut link, at a down host, at an unbound
    port, or at a full queue (208 KiB).
  - Swarm adds two kinds: loss and duplication. A crash frees the host's ports.
- Shrinking.
  - `FaultKind`, `FaultKinds` and `Config.fault_kinds` mask the swarm mix after the
    draw. `World.activeFaults` lists what a seed drew.
  - On its first failure, the runner turns off one kind at a time, and the skew, while
    the seed fails the same way. It prints the result and puts `--fault-kinds` in the
    replay command. `--no-shrink` skips it.
- macOS.
  - `zig build -Dtarget=aarch64-macos` and `x86_64-macos` now compile, test binaries
    included (`just cross`, part of `just ci`). They are untested at runtime; nobody has
    run them on a Mac yet.
  - The test suite ran as aarch64-linux under qemu (`just aarch64`). It was the first
    time the aarch64 fiber switch ran at all, and it found three bugs (below).
- All M1–M5 digests are unchanged: every new draw comes after the old ones, and skew
  is off by default.

What was hard:

- Keeping old hashes stable while adding draws.
  - Skew is drawn from the setup stream after everything else.
  - The two datagram fault rates are drawn at the end of `Net.Faults.draw`, which is
    also the last use of that stream before skew.
  - A datagram's latency comes from the network stream, but only when a datagram is
    sent, so stream-only workloads are untouched.
- Shrinking by error name alone was wrong.
  - The log workload fails with `TaskFailed` both when a swarm `NoSpaceLeft` stops the
    store and when its planted bug loses a record.
  - "Same failure" now also compares the failing task's error.
  - Even so, a shrunk replay is a different run of the same seed: with fewer kinds
    there are fewer random draws, so the schedule moves. Only the failure stays.
- aarch64, under qemu. The first run looked very slow; in fact it was hung, at 1s of
  CPU in 24 minutes: a crash, then a deadlock in the crash handler. Three bugs, all
  in `fiber.zig`, details in `docs/fibers.md`:
  - `.x30` in the clobber list is ignored by LLVM; only `.lr` works.
  - `.x18` is missing, which is right on Darwin and wrong on Linux.
  - The trampoline did not clear the link register, so Debug's stack-trace-on-free
    unwound out of the fiber into garbage.

  The first two are in std 0.17.1's own fiber code. After the fixes, all tests pass in
  every mode on aarch64, and the runner's digests equal the x86_64 ones: a seed
  replays the same across architectures.
- `Stat.nlink` is `u16` on macOS: the first, and so far only, compile error there.
- None of the planted bugs needs a fault: every shrink so far ends at "fault kinds none".
  Nothing in the repository yet fails only under a fault, which would show shrinking
  keep a kind; the mask itself is tested with UDP duplicates kept and loss removed.

Open questions (for the owner), adding to the list:

21. A real-clock deadline ignores steps during the wait; Linux `CLOCK_REALTIME`
    absolute sleeps do not. Model it (re-arm the timer at each step), or document?
22. Should swarm turn clock skew on by itself for some seeds? Today it is a separate
    flag, so that old swarm digests did not move.
23. Shrinking stops at fault kinds. Lower rates and a shorter run (stop at the failure
    time) are the next steps; worth it before there is a workload that needs them?
24. Run the test suite on a real Mac (both archs) before claiming macOS support. The
    x30 fix matters there too: before it, an Apple Silicon run would most likely have
    crashed.
25. Report the aarch64 `lr`/`x18` clobber gaps in std 0.17.1 upstream, with the
    `rsi`/`x1` one from M1?

Correction (same day): writing the upstream draft, the x86_64 `rsi` crash from M0/M1 did
not reproduce with 0.17.1 (standalone program, and norn's suite in ReleaseFast with the
clobber put back). The aarch64 `lr` and `x18` bugs do reproduce against std's own
switch, and each alone crashes it. `docs/fibers.md` and `src/fiber.zig` are updated.
The entries above are left as written.

## 2026-12-16: 0.1.0, ready for bifrost

What: norn as a package (build.zig.zon 0.1.0, CHANGELOG, README section checked from a
separate consumer project, both with a `.path` dependency and with `zig fetch --save`);
`World.spawnMain` / `restartMain` / `exitCode` as public API; workload `http`; the C-code
limit documented.

- `spawnMain` gives processes to hosts. A task belongs to the process of the task that
  created it, a handle to the process of the task that opened it. When `main` returns,
  norn kills the process's other tasks, closes its handles (peers see streams end,
  listeners refuse), frees its memory through a tracking allocator, and records an
  `exit` event (new trace kind, appended, so every old digest is unchanged).
- The `http` workload needed no new `Io` op: `std.http` server and client run on what
  M1-M3 built. It did find two bugs in std 0.17.1's `std.http.Client`:
  1. When sending a request fails, `Request.deinit` sees the reader still `.ready` and
     returns the dead connection to the pool. Every later request reuses it and fails
     at once: a client stuck forever after one reset. Shrinking kept two fault kinds
     (`net_reset`, `net_split`): the first failure in the repository that needs faults.
  2. In `fetch` with a `response_writer`, a read error inside a content-length body
     (reset, or a cancel from a timeout) leaves `bodyErr()` null, and `fetch` unwraps
     it: a panic. Seed 852 of 1000 under swarm.
  The workload works around both (request API instead of `fetch`, and the connection
  marked `closing` on any error); a control run without the workaround is stuck again.

What was hard: the second bug showed up in ReleaseSafe as a null unwrap on a different
line of `fetch` (`req.connection.?`), which looked like memory corruption in norn. The
Debug build's error return trace pointed at the real line.

Open questions (for the owner):

26. Report the two `std.http.Client` bugs upstream, with the seeds and a standalone
    reproduction?
27. `spawnMain` frees a process's leaked memory silently. Report leaks per process
    (like `DebugAllocator`), as a warning or as a failure?
28. A crash in a host whose `main` holds state outside the process (a global "database",
    like the workload's oracle) is fine; but an `Io.Mutex` living outside the process and
    held by a killed task stays locked. Document, or detect?


## 2026-12-16: 0.2.0, diagnostics for bifrost

What: open questions 19, 27, 2 and 7.

- `World.unpartition(a, b)` removes the scenario's cuts between `a` and `b` and leaves
  everything else: other cuts, swarm weather, faults. The `http` nemesis now ends each
  cut on time and heals once at the end.
- Leak reports: a process has two tracked allocators now, `init.gpa` (checked when `main`
  returns) and one for what norn builds (arena, argv, environment), which never counts.
  Reports give counts and bytes only, never addresses, so they are deterministic.
- `norn.logFn` and `src/test_runner.zig`. A library cannot set `std_options`: only the
  root file can, and under `zig build test` that is the test runner. A custom runner
  (`.test_runner = .{ .path = norn_dep.path("src/test_runner.zig"), .mode = .simple }`)
  can `@import("norn")` and gets the same module instance as the tests, so it sees the
  running world. Checked from a consumer project: a test whose simulated code logs at
  `.err` fails 50 times over under std's runner and passes under norn's.
- Panics: `std.debug.defaultPanic` calls `crashHandler` on `std.Options.debug_io`, the
  process-wide `Threaded`, not on norn's `Io`, so that hook never reaches norn. But it
  ends in `abort`, which raises SIGABRT before anything else, so a SIGABRT handler
  (installed the first time a world runs) prints the seed after std's stack trace.
  `zig build panic-check` runs a program that panics in a task and checks the output.

What was hard: finding a hook for panics and logs that works without the root file.
There is none for logs; for panics, SIGABRT is the only point every root shares.

Found on the way: `Net.cut` skips a pair that is already unreachable, which includes a
swarm weather cut. A scenario partition made during weather is then lost when the
weather ends. Fixing it changes swarm digests; left for a decision (question 29).

Open questions (for the owner):

29. Fix `Net.cut` so a scenario cut made during swarm weather is kept (changes swarm
    digests of workloads that partition: kv, http)?
30. The SIGABRT handler is installed process-wide and stays. Restore the previous handler
    when no world is running, or leave it (it returns at once when no world is active)?

## 2026-12-22: 0.2.0, partitions lost in swarm weather; hosted CI

What:

- Fixed question 29. `Net.cut` skipped a link that swarm weather had already cut, so the
  partition ended when the weather did. A probe over 200 swarm seeds, one partition each,
  lost it in 47. Weather had the mirror problem: it skipped links the scenario had cut,
  so `unpartition` could end the weather early. The two are now separate layers. The new
  test covers both orders and fails without the fix.
- The correct workloads still pass 1000 swarm seeds each, `kv` and `http` also with
  clock skew. Digests without faults are unchanged; swarm digests of workloads that
  partition moved, and `docs/demo-run.md` has the new one.
- `just find-bugs` failed on a fresh clone because `zig-out/` did not exist. The recipe
  creates it now.
- `.github/workflows/ci.yml`: `just ci` in three parallel parts, plus the tests natively
  on aarch64 Linux and on macOS.

What was hard: nothing in the repository failed because of the bug. The planted bugs were
still found, since most seeds kept their partitions; only probing the link showed it.

First macOS run (question 24, half answered): on GitHub's aarch64 runner all 76 tests pass
in Debug, ReleaseSafe and ReleaseFast with no change to the code, and the 200-seed swarm
digests of `kv` and `http` equal those of x86_64 and aarch64 Linux. x86_64 macOS is still
only compiled.
