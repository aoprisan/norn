//! norn: a deterministic simulation implementation of `std.Io`.
//!
//! Give the code under test `world.io(host)` instead of a real `Io`. Every task runs on
//! one OS thread, ordered by a seeded PRNG; time is virtual; nothing reaches the OS.

const std = @import("std");

pub const World = @import("World.zig");
pub const Config = World.Config;
pub const Faults = World.Faults;
pub const TraceMode = @import("Trace.zig").Mode;

/// Called by every `std.Io` operation norn does not model. Never falls back to real I/O.
pub fn unsupported(comptime op: []const u8) noreturn {
    if (World.active) |w| std.debug.panic(
        "norn: unsupported std.Io operation: {s} (seed 0x{x:0>16}, step {d})",
        .{ op, w.seed(), w.step },
    );
    @panic("norn: unsupported std.Io operation: " ++ op);
}

pub const Seeds = struct {
    first: u64 = World.default_seed,
    count: u32 = 1,

    /// Seed number `i`. Seeds are spread with the golden-ratio increment, so consecutive
    /// runs start from unrelated PRNG states.
    pub fn get(s: Seeds, i: u32) u64 {
        return s.first +% @as(u64, i) *% 0x9e3779b97f4a7c15;
    }
};

pub const RunOptions = struct {
    gpa: std.mem.Allocator,
    seeds: Seeds = .{},
    hosts: []const []const u8,
    faults: Faults = .none,
    max_steps: u64 = 50_000_000,
    max_virtual_time: World.Duration = .fromSeconds(3600),
    stack_size: usize = 256 * 1024,
    trace: TraceMode = .ring,
};

pub const RunError = error{ ScenarioFailed, OutOfMemory, TooManyHosts, DuplicateHost };

/// Runs `scenario` once per seed. On the first failure it prints the seed, step, virtual
/// time, what every task was doing, and how to replay it, then returns
/// `error.ScenarioFailed`.
pub fn run(opts: RunOptions, comptime scenario: fn (*World) anyerror!void) RunError!void {
    for (0..opts.seeds.count) |i| {
        const s = opts.seeds.get(@intCast(i));
        const w = try World.init(opts.gpa, .{
            .seed = s,
            .hosts = opts.hosts,
            .faults = opts.faults,
            .max_steps = opts.max_steps,
            .max_virtual_time = opts.max_virtual_time,
            .stack_size = opts.stack_size,
            .trace = opts.trace,
        });
        defer w.deinit();
        scenario(w) catch |err| {
            var buf: [4096]u8 = undefined;
            const stderr = std.debug.lockStderr(&buf);
            defer std.debug.unlockStderr();
            const out = &stderr.file_writer.interface;
            out.print("norn: seed 0x{x:0>16} FAIL: error.{s}\n", .{ s, @errorName(err) }) catch {};
            w.writeReport(out) catch {};
            out.print("replay: .seeds = .{{ .first = 0x{x:0>16}, .count = 1 }}\n", .{s}) catch {};
            return error.ScenarioFailed;
        };
    }
}

test {
    _ = @import("fiber.zig");
    _ = @import("Prng.zig");
    _ = @import("Trace.zig");
    _ = World;
    _ = @import("tests.zig");
    _ = @import("Disk.zig");
    _ = @import("disk_tests.zig");
    _ = @import("Net.zig");
    _ = @import("net_tests.zig");
}
