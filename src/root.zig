//! norn: a deterministic simulation implementation of `std.Io`.
//!
//! Give the code under test `world.io(host)` instead of a real `Io`. Every task runs on
//! one OS thread, ordered by a seeded PRNG; time is virtual; nothing reaches the OS.

const std = @import("std");

pub const World = @import("World.zig");
pub const Config = World.Config;
pub const Faults = World.Faults;
pub const FaultKind = World.FaultKind;
pub const FaultKinds = World.FaultKinds;
pub const TraceMode = @import("Trace.zig").Mode;

/// Install as `std_options.logFn` in a root file you control (a sim binary), or use norn's
/// test runner (`src/test_runner.zig`) under `zig build test`. See `World.logFn`.
pub const logFn = World.logFn;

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
    /// Where to read `NORN_SEED` from, e.g. `std.testing.environ`. When it is set, only
    /// that seed runs: `NORN_SEED=0x... zig build test` replays a failure. 0.17 has no
    /// global environment, so norn only sees one it is given.
    environ: ?std.process.Environ = null,
};

pub const RunError = error{ ScenarioFailed, OutOfMemory, TooManyHosts, DuplicateHost, InvalidNornSeed };

/// Runs `scenario` once per seed. On the first failure it prints the seed, step, virtual
/// time, what every task was doing, and how to replay it, then returns
/// `error.ScenarioFailed`.
pub fn run(opts: RunOptions, comptime scenario: fn (*World) anyerror!void) RunError!void {
    const seeds = try seedsOf(opts);
    for (0..seeds.count) |i| {
        const s = seeds.get(@intCast(i));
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
            out.print("replay: NORN_SEED=0x{x:0>16} (needs RunOptions.environ), or .seeds = .{{ .first = 0x{x:0>16} }}\n", .{ s, s }) catch {};
            return error.ScenarioFailed;
        };
    }
}

fn seedsOf(opts: RunOptions) RunError!Seeds {
    const env = opts.environ orelse return opts.seeds;
    const text = env.getAlloc(opts.gpa, "NORN_SEED") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return opts.seeds,
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidWtf8 => return error.InvalidNornSeed,
    };
    defer opts.gpa.free(text);
    const s = std.fmt.parseInt(u64, text, 0) catch return error.InvalidNornSeed;
    if (s == 0) return error.InvalidNornSeed;
    return .{ .first = s, .count = 1 };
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
    _ = @import("runner_tests.zig");
    _ = @import("clock_tests.zig");
    _ = @import("udp_tests.zig");
    _ = @import("main_tests.zig");
}
