# CLAUDE.md: norn

norn is a deterministic simulation implementation of Zig 0.17's `std.Io`.
Read `README.md` and `docs/DESIGN.md` first. The milestone table in DESIGN.md is the plan.

## Ground rules

- Zig version: 0.17.x only. Check with `zig version` before starting. Do not use APIs
  from memory: find `lib_dir` in `zig env` output and open `<lib_dir>/std/Io.zig` and read the real vtable.
  Your training data mostly predates 0.17; pre-0.16 I/O code (`std.io`, `std.fs` readers
  and writers, old `std.net`) is wrong here.
- Determinism is the product. Never add code whose behaviour depends on real time,
  real threads, pointer addresses, hash map iteration order or OS calls.
- An `Io` operation norn does not simulate must call `norn.unsupported("name")`.
  Never pass through to the real OS.
- Every new feature comes with a determinism test: run 200 seeds twice, all trace
  hashes must match.
- Keep public API small. Anything not in DESIGN.md section 3 stays private until discussed.

## Workflow

- Use the justfile: `just` lists recipes. `just ci` must pass before a commit.
- Work milestone by milestone. At the end of each milestone, update the table in
  `docs/DESIGN.md` and write a short note in `docs/log.md` (date, what, what was hard).
- Start with M0: produce `docs/io-ops.md`, one row per `std.Io` vtable function with
  columns: name, what it does, norn plan (simulate / unsupported / later), notes.
  Stop and show it before writing M1 code.

## Style

- `zig fmt` always.
- Allocator and `Io` passed explicitly, never global.
- Errors: precise error sets on public functions.
- Comments explain why, not what.
