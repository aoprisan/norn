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
