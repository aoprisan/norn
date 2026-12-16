//! Stackful fibers: context switch, stacks and entry setup.
//!
//! The context switch is vendored from Zig 0.17.1 `lib/std/Io/fiber.zig` (MIT, Copyright (c)
//! Zig contributors), x86_64 and aarch64 only. Changes from std's clobber lists:
//! - `rsi` / `x1` carry the `Switch` pointer as a tied input/output operand, and std also
//!   lists them as clobbers. A ReleaseFast crash was once blamed on this; it no longer
//!   reproduces, but the contradiction stays removed.
//! - aarch64: `lr` is added (LLVM ignores `x30`), and `x18` outside Darwin and Windows.
//!   Both crash std's own switch on aarch64-linux.
//! On every Zig upgrade, diff this against std's copy. See docs/fibers.md.

const std = @import("std");
const builtin = @import("builtin");

pub const supported = switch (builtin.cpu.arch) {
    .aarch64, .x86_64 => true,
    else => false,
};

/// Saved cpu state of a fiber that is not running.
pub const Context = switch (builtin.cpu.arch) {
    .aarch64 => extern struct {
        sp: u64,
        fp: u64,
        pc: u64,
    },
    .x86_64 => extern struct {
        rsp: u64,
        rbp: u64,
        rip: u64,
    },
    else => |arch| @compileError("norn: fibers not implemented for " ++ @tagName(arch)),
};

const Switch = extern struct { old: *Context, new: *Context };

/// Saves the current cpu state into `old` and resumes `new`. Returns when something
/// switches back to `old`.
pub fn switchTo(old: *Context, new: *Context) void {
    const s: Switch = .{ .old = old, .new = new };
    _ = contextSwitch(&s);
}

/// x18 is the platform register: reserved on Darwin and Windows (LLVM rejects clobbering
/// it there), an ordinary temporary elsewhere. std 0.17.1 leaves it off on every OS; on
/// aarch64-linux LLVM then keeps a live value in x18 across the switch, and the
/// scheduler crashed on a pointer a fiber had overwritten.
const aarch64_clobbers = blk: {
    var c: std.lang.assembly.Clobbers = .{
        .x0 = true,
        .x2 = true,
        .x3 = true,
        .x4 = true,
        .x5 = true,
        .x6 = true,
        .x7 = true,
        .x8 = true,
        .x9 = true,
        .x10 = true,
        .x11 = true,
        .x12 = true,
        .x13 = true,
        .x14 = true,
        .x15 = true,
        .x16 = true,
        .x17 = true,
        .x19 = true,
        .x20 = true,
        .x21 = true,
        .x22 = true,
        .x23 = true,
        .x24 = true,
        .x25 = true,
        .x26 = true,
        .x27 = true,
        .x28 = true,
        .x30 = true,
        // LLVM ignores `x30` as a clobber; only `lr` keeps it from holding a value across.
        .lr = true,
        .z0 = true,
        .z1 = true,
        .z2 = true,
        .z3 = true,
        .z4 = true,
        .z5 = true,
        .z6 = true,
        .z7 = true,
        .z8 = true,
        .z9 = true,
        .z10 = true,
        .z11 = true,
        .z12 = true,
        .z13 = true,
        .z14 = true,
        .z15 = true,
        .z16 = true,
        .z17 = true,
        .z18 = true,
        .z19 = true,
        .z20 = true,
        .z21 = true,
        .z22 = true,
        .z23 = true,
        .z24 = true,
        .z25 = true,
        .z26 = true,
        .z27 = true,
        .z28 = true,
        .z29 = true,
        .z30 = true,
        .z31 = true,
        .p0 = true,
        .p1 = true,
        .p2 = true,
        .p3 = true,
        .p4 = true,
        .p5 = true,
        .p6 = true,
        .p7 = true,
        .p8 = true,
        .p9 = true,
        .p10 = true,
        .p11 = true,
        .p12 = true,
        .p13 = true,
        .p14 = true,
        .p15 = true,
        .fpcr = true,
        .fpsr = true,
        .ffr = true,
        .memory = true,
    };
    if (!builtin.os.tag.isDarwin() and builtin.os.tag != .windows) c.x18 = true;
    break :blk c;
};

inline fn contextSwitch(s: *const Switch) *const Switch {
    return switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
            \\ ldp x0, x2, [x1]
            \\ ldr x3, [x2, #16]
            \\ mov x4, sp
            \\ stp x4, fp, [x0]
            \\ adr x5, 0f
            \\ ldp x4, fp, [x2]
            \\ str x5, [x0, #16]
            \\ mov sp, x4
            \\ br x3
            \\0:
            : [received_message] "={x1}" (-> *const Switch),
            : [message_to_send] "{x1}" (s),
            : aarch64_clobbers),
        .x86_64 => asm volatile (
            \\ movq 0(%%rsi), %%rax
            \\ movq 8(%%rsi), %%rcx
            \\ leaq 0f(%%rip), %%rdx
            \\ movq %%rsp, 0(%%rax)
            \\ movq %%rbp, 8(%%rax)
            \\ movq %%rdx, 16(%%rax)
            \\ movq 0(%%rcx), %%rsp
            \\ movq 8(%%rcx), %%rbp
            \\ jmpq *16(%%rcx)
            \\0:
            : [received_message] "={rsi}" (-> *const Switch),
            : [message_to_send] "{rsi}" (s),
            : .{
              .rax = true,
              .rcx = true,
              .rdx = true,
              .rbx = true,
              .rdi = true,
              .r8 = true,
              .r9 = true,
              .r10 = true,
              .r11 = true,
              .r12 = true,
              .r13 = true,
              .r14 = true,
              .r15 = true,
              .mm0 = true,
              .mm1 = true,
              .mm2 = true,
              .mm3 = true,
              .mm4 = true,
              .mm5 = true,
              .mm6 = true,
              .mm7 = true,
              .zmm0 = true,
              .zmm1 = true,
              .zmm2 = true,
              .zmm3 = true,
              .zmm4 = true,
              .zmm5 = true,
              .zmm6 = true,
              .zmm7 = true,
              .zmm8 = true,
              .zmm9 = true,
              .zmm10 = true,
              .zmm11 = true,
              .zmm12 = true,
              .zmm13 = true,
              .zmm14 = true,
              .zmm15 = true,
              .zmm16 = true,
              .zmm17 = true,
              .zmm18 = true,
              .zmm19 = true,
              .zmm20 = true,
              .zmm21 = true,
              .zmm22 = true,
              .zmm23 = true,
              .zmm24 = true,
              .zmm25 = true,
              .zmm26 = true,
              .zmm27 = true,
              .zmm28 = true,
              .zmm29 = true,
              .zmm30 = true,
              .zmm31 = true,
              .fpsr = true,
              .fpcr = true,
              .mxcsr = true,
              .rflags = true,
              .dirflag = true,
              .memory = true,
            }),
        else => |arch| @compileError("norn: fibers not implemented for " ++ @tagName(arch)),
    };
}

/// A fiber stack: an anonymous mapping whose lowest page is inaccessible, so an overflow
/// faults instead of silently corrupting the neighbouring memory. std's segfault handler
/// runs on its own signal stack and reports it with a stack trace.
pub const Stack = struct {
    mapping: []align(std.heap.page_size_min) u8,

    pub const guard_size = std.heap.page_size_max;

    pub fn alloc(size: usize) error{OutOfMemory}!Stack {
        const usable = std.mem.alignForward(usize, size, std.heap.page_size_max);
        const mapping = std.posix.mmap(
            null,
            usable + guard_size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        ) catch return error.OutOfMemory;
        errdefer std.posix.munmap(mapping);
        std.process.protectMemory(@alignCast(mapping[0..guard_size]), .{}) catch
            return error.OutOfMemory;
        return .{ .mapping = mapping };
    }

    pub fn free(stack: Stack) void {
        std.posix.munmap(stack.mapping);
    }

    pub fn usableSize(stack: Stack) usize {
        return stack.mapping.len - guard_size;
    }
};

/// Returns a context that, when switched to, starts running `entry` at the top of `stack`.
/// `entry` must never return: a finished fiber switches away for good.
pub fn initContext(stack: Stack, comptime entry: fn () callconv(.c) noreturn) Context {
    const top = std.mem.alignBackward(usize, @intFromPtr(stack.mapping.ptr) + stack.mapping.len, 16);
    // A null return address on top of the stack makes the frame-pointer unwinder stop
    // cleanly, so stack traces taken on a fiber end at the fiber's entry.
    @as(*usize, @ptrFromInt(top - @sizeOf(usize))).* = 0;
    const trampoline = Trampoline(entry).start;
    return switch (builtin.cpu.arch) {
        // As if `trampoline` had just been called: the return address slot is on the stack.
        .x86_64 => .{ .rsp = top - 8, .rbp = 0, .rip = @intFromPtr(&trampoline) },
        .aarch64 => .{ .sp = top, .fp = 0, .pc = @intFromPtr(&trampoline) },
        else => comptime unreachable,
    };
}

fn Trampoline(comptime entry: fn () callconv(.c) noreturn) type {
    return struct {
        fn start() callconv(.naked) noreturn {
            switch (builtin.cpu.arch) {
                .x86_64 => asm volatile ("jmp %[f:P]"
                    :
                    : [f] "X" (&entry),
                ),
                // A null link register, as the null return address slot is on x86_64:
                // unwinders (Debug allocators capture traces on free) stop at the entry
                // instead of walking into the scheduler's frame with a fiber's registers.
                .aarch64 => asm volatile (
                    \\ mov x30, xzr
                    \\ b %[f]
                    :
                    : [f] "X" (&entry),
                ),
                else => comptime unreachable,
            }
        }
    };
}

test "ping-pong between two fibers" {
    const T = struct {
        var main_ctx: Context = undefined;
        var a_ctx: Context = undefined;
        var b_ctx: Context = undefined;
        var log: [8]u8 = undefined;
        var len: usize = 0;

        fn a() callconv(.c) noreturn {
            for (0..3) |_| {
                log[len] = 'a';
                len += 1;
                switchTo(&a_ctx, &b_ctx);
            }
            switchTo(&a_ctx, &main_ctx);
            unreachable;
        }
        fn b() callconv(.c) noreturn {
            while (true) {
                log[len] = 'b';
                len += 1;
                switchTo(&b_ctx, &a_ctx);
            }
        }
    };
    const sa: Stack = try .alloc(64 * 1024);
    defer sa.free();
    const sb: Stack = try .alloc(64 * 1024);
    defer sb.free();
    T.a_ctx = initContext(sa, T.a);
    T.b_ctx = initContext(sb, T.b);
    switchTo(&T.main_ctx, &T.a_ctx);
    try std.testing.expectEqualStrings("ababab", T.log[0..T.len]);
}
