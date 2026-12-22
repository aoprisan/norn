# Fibers: which context switch norn uses (Zig 0.17.1)

Answers DESIGN.md open question 1. Line numbers are Zig 0.17.1 `lib/std`.

## Requirement

All tasks (`io.async`, `io.concurrent`, `Group.async`, the scenario's `world.spawn`) run
as stackful fibers on **one OS thread**. Any vtable call (`futexWait`, `sleep`,
`operate`, `await`, ...) may suspend the current fiber and return to the scheduler, which
picks the next runnable fiber with the seeded PRNG. Needed: create a fiber on a given
stack with an entry function, switch between fibers, on x86_64-linux and aarch64-linux
first, macOS next. No threads, no thread-locals that matter, no signal-driven control flow.

## Options

### 1. Own context switch (vendored from `std.Io.fiber`)

About 30 lines of inline asm per arch for the switch itself, plus a naked entry
trampoline and stack setup (~100 lines per arch in total).

### 2. `std.Io.fiber` directly, or the evented backends

- In 0.17, `Io.Evented` is just an alias: `Uring` on Linux, `Kqueue` on the BSDs,
  `Dispatch` on Darwin, gated on `fiber.supported` (`Io.zig:30-36`).
- `std.Io.fiber` (`Io/fiber.zig`, 323 lines) is public and small:
  - `supported` is true for x86_64, aarch64 and riscv64 (keyed on CPU only, `fiber.zig:1-4`);
  - `Context` holds sp, fp and pc;
  - `contextSwitch(*const Switch) *const Switch` saves sp/fp/pc and declares every other
    register (including SIMD and FP control) clobbered, so the compiler saves only what is
    live.
  - No stack allocation, no entry trampoline, no guard pages, no Windows TIB handling.
- `Uring`, `Kqueue` and `Dispatch` are **not reusable**. They are built around a thread
  pool, thread-locals, work-stealing ready queues and the OS event queue (io_uring,
  kqueue, GCD). Their stacks are plain heap allocations without guard pages
  (60 MiB in Uring and Dispatch, 4 MiB in Kqueue).
- Only `fiber.zig` can be used standalone, by supplying our own stacks and trampolines.

**Recorded in M0, not reproduced since:** using `std.Io.fiber.contextSwitch` from a
standalone program was seen to segfault in ReleaseFast on x86_64. The asm lists `rsi`
both as the tied input/output operand (`fiber.zig:255-256`) and as a clobber
(`fiber.zig:262`), and LLVM was taken to drop the load of the `Switch` pointer into
`rsi`. norn removes `.rsi = true` (and `.x1 = true` on aarch64, same pattern), which is
harmless either way.

On 2026-12-16 (M6) this did **not** reproduce with Zig 0.17.1 on x86_64:
- a standalone ping-pong over std's own switch prints the right output in Debug,
  ReleaseSafe and ReleaseFast;
- norn's fiber test and its whole suite pass in ReleaseFast with `.rsi = true` put back.

The survey was first done on 0.16.0, then redone on 0.17.1, and the log does not say
which version showed the crash. Treat it as unconfirmed: the tied-operand-plus-clobber
pattern is contradictory, but there is no failing program for it. The aarch64 bugs
below do reproduce against std.

### 3. zio's coroutine core (`lalinsky/zio`)

- MIT, version 0.20.1 (commit `db41959`, 2026-12-14), `minimum_zig_version = "0.17.0"`.
  Its coroutine demo builds and runs with 0.17.1 in Debug and ReleaseFast.
- `zio.coro` (`src/coro/`): `Coroutine.setup/step/yield/yieldTo`, `switchContext`,
  `StackPool`. Same sp/fp/pc design as std, without the tied-register bug. Usable without
  zio's event loop.
- Very complete: x86_64, aarch64, arm, riscv, loongarch, Windows (TIB), macOS, BSDs; TSan
  fiber hooks, valgrind stack registration, a sentinel frame for unwinding.
- Stacks: mmap'd reserve with a guard page, committed on demand by its own SIGSEGV
  handler on a sigaltstack (8 MiB reserved, 256 KiB committed by default).
- Costs: not a separate package (the coroutine code imports other parts of zio); a
  `threadlocal` updated on every switch; its own SIGSEGV handler next to std's; an
  external, single-maintainer dependency that must track Zig releases.

## What was tested (x86_64-linux, Zig 0.17.1)

A ping-pong program with two fibers and the main context, on 256 KiB stacks:

- 3 rounds of A -> B -> A switching, then back to main: correct in all modes with the
  fixed switch.
- **Error return traces work on a fiber** (Debug).
- **`std.debug.dumpCurrentStackTrace` works on a fiber**, and the frame-pointer unwinder
  stops cleanly **if the top return-address slot of the fiber stack is zeroed**.
  Without that it prints a junk frame and "unwind error".
- **Guard pages**: stack from `mmap`, lowest page `mprotect`ed to `PROT_NONE`, infinite
  recursion on the fiber. std's own segfault handler (it runs on a sigaltstack,
  `SA_ONSTACK`) printed `Segmentation fault at address ...` with the full recursion trace
  of the fiber. So norn needs no signal handler of its own for overflow reporting.
  (`std.posix.mprotect` does not exist in 0.17; use `std.os.linux.mprotect` or
  `std.process.protectMemory`.)
- Compiles for aarch64-linux, aarch64-macos and x86_64-macos. aarch64-linux runs under
  qemu user mode (`just aarch64`, M6); aarch64-linux and aarch64-macos also run
  natively in CI. x86_64-macos has not been run.

**Three more aarch64 bugs, found in M6** the first time the suite ran on aarch64 (qemu).
Before that it had only been compiled. The first two are in std 0.17.1's aarch64 switch
too.
- `x30` in the clobber list does nothing: LLVM only honours the name `lr`. In
  ReleaseFast it kept a global's address in x30 across the switch and crashed after
  it. norn lists `.lr` as well.
- `x18`, the platform register, is not in the list. That is right on Darwin and Windows,
  where it is reserved and LLVM rejects the clobber. On Linux it is an ordinary
  temporary, and the scheduler read back a task pointer a fiber had overwritten. norn
  adds `.x18` except on Darwin and Windows.
- The trampoline left the scheduler's `x30` in place. In Debug, `testing.allocator`
  captures a stack trace on every free, and the DWARF unwinder followed that link
  register out of the fiber into the scheduler's frame and segfaulted. Then the crash
  handler deadlocked, which looked like a hang. The trampoline now zeroes `x30`, the
  aarch64 counterpart of the null return address on x86_64.
- Against std as shipped, a standalone ping-pong crashes on aarch64-linux in ReleaseSafe
  and ReleaseFast. It still crashes with `.lr` alone or with `.x18` alone, and works with
  both, so each bug is enough to crash it.
- With the fixes, the 66 tests pass on aarch64-linux in all three modes, and the
  runner's digests match x86_64 bit for bit (bank, log under swarm, echo, kv: 200 seeds
  each).

The essential setup, for reference:

```zig
fn trampoline() callconv(.naked) noreturn {
    asm volatile (switch (builtin.cpu.arch) {
            .x86_64 => "jmp %[f:P]",
            .aarch64 => "b %[f]",
            else => unreachable,
        }
        :
        : [f] "X" (&fiberEntry),
    );
}

fn initContext(stack: []align(16) u8) Context {
    const top = std.mem.alignBackward(usize, @intFromPtr(stack.ptr) + stack.len, 16);
    @as(*usize, @ptrFromInt(top - 8)).* = 0; // null return address: unwinder stops here
    return switch (builtin.cpu.arch) {
        .x86_64 => .{ .rsp = top - 8, .rbp = 0, .rip = @intFromPtr(&trampoline) },
        .aarch64 => .{ .sp = top, .fp = 0, .pc = @intFromPtr(&trampoline) },
        else => unreachable,
    };
}
```

## Comparison

| | 1. own (vendored) | 2. `std.Io.fiber` direct | 3. zio.coro |
|---|---|---|---|
| x86_64 / aarch64 Linux | yes | yes | yes |
| macOS | same asm | same asm | yes |
| Windows | no (needs TIB) | no | yes |
| ReleaseFast | correct (fixed clobbers) | **crashes on aarch64-linux** (`lr`, `x18`; below); x86_64 fine | correct |
| Guard pages | ~20 lines (mmap + mprotect), std handler reports overflow | none | yes, plus stack growth |
| Stack traces on fibers | yes, with a null top slot | same | yes (sentinel frame) |
| Extra global state | none | none | thread-local, SIGSEGV handler |
| Dependency risk | none; asm syntax may change between Zig releases | std-internal API, changed in each release so far, has the aarch64 bugs | external, single maintainer |
| Size | ~100 lines per arch | 0 | whole zio package |

## Recommendation

**Option 1: norn's own context switch, vendored from `std/Io/fiber.zig` with the
clobber fix**, behind a tiny internal interface (`Fiber.init(stack, entry)`,
`Fiber.switchTo(from, to)`), as DESIGN.md already planned.

- It is the smallest thing that does exactly what norn needs, with no thread-locals or
  signal handlers to interfere with determinism or with std's crash output.
- Starting from std's asm means it follows the same ABI conventions as Zig's own evented
  backends; on each Zig upgrade, diff `std/Io/fiber.zig` against the vendored copy.
- Stacks: `mmap` per fiber with a `PROT_NONE` guard page below, size from
  `Config.stack_size` (default 256 KiB), pooled and reused. Stack memory addresses do
  not feed into scheduling, so they cannot affect determinism.
- Arches: x86_64 and aarch64 in M1 (riscv64 is a copy away). CI runs Debug, ReleaseSafe
  and ReleaseFast, since clobber bugs only show up in optimized builds.
- zio stays the fallback if Windows support is ever wanted; the internal interface keeps
  that swap cheap.

Possible follow-up: report the aarch64 `lr`/`x18` gaps upstream; the `rsi`/`x1` pattern
only as a cleanup, since it no longer reproduces (the owner files it; a draft exists).
