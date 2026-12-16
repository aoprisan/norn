# Kickoff prompt for Claude Code

Paste this as the first message in a Claude Code session started in this folder.

---

You are starting the norn project: a deterministic simulation implementation of Zig 0.17's
`std.Io`. Read `CLAUDE.md`, `README.md` and `docs/DESIGN.md` fully before doing anything.

Then do milestone M0 only:

1. Run `zig version` and confirm it is 0.17.x. If not, stop and tell me.
2. Run `just init` to scaffold `build.zig` and `build.zig.zon`. Set up a library module
   named `norn`, a `test` step, and placeholder `sim` and `demo` executables that print
   "not implemented" so the justfile recipes resolve.
3. Find `lib_dir` in `zig env`. Read `std/Io.zig` and the `std/Io/` directory
   (`Threaded.zig`, `Evented.zig` and anything else there).
4. Write `docs/io-ops.md`: one row per function in the `std.Io` vtable, with columns
   name | what it does | norn plan (simulate / unsupported / later) | notes.
   Add a section listing places in std that do I/O without going through `std.Io`
   (direct `std.posix` / syscalls), since those break determinism.
5. Write `docs/fibers.md`: compare the three fiber options in DESIGN.md section 2
   (own context switch, `std.Io.Evented` internals, zio), with a recommendation.
   Check how `Evented` switches tasks in 0.17 and whether any of it is reusable.
6. Write `docs/main-entry.md`: how `std.process.Init` works in 0.17 and how a program's
   `main` could be started unchanged inside a simulated host.
7. Correct anything in `docs/DESIGN.md` section 3 that does not match the real 0.17 API.
8. Add a first entry to `docs/log.md`, run `just ci` (format check and an empty test
   pass are enough), commit with message "M0: std.Io survey".

Then stop and summarise: number of vtable ops, how many to simulate in M1, your fiber
recommendation, and the open questions you need me to decide. Do not start M1.
