//! Shared test helpers: the determinism check every feature's tests go through.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const World = @import("World.zig");
const root = @import("root.zig");

pub const determinism_seeds = 200;

pub const SeedEffect = enum {
    /// Concurrent scenario: different seeds must give different schedules.
    must_vary,
    /// Single-task scenario: there is nothing to schedule, so the trace may not vary.
    may_be_constant,
};

/// Runs `scenario` for `n` seeds, twice each. Same seed must give the same trace hash.
pub fn expectDeterministic(
    comptime scenario: fn (*World) anyerror!void,
    hosts: []const []const u8,
    n: u32,
    effect: SeedEffect,
) !void {
    return expectDeterministicFaults(scenario, hosts, n, effect, .none);
}

pub fn expectDeterministicFaults(
    comptime scenario: fn (*World) anyerror!void,
    hosts: []const []const u8,
    n: u32,
    effect: SeedEffect,
    faults: World.Faults,
) !void {
    const seeds: root.Seeds = .{};
    var distinct = false;
    var first_hash: ?u64 = null;
    for (0..n) |i| {
        const s = seeds.get(@intCast(i));
        const a = try runOnce(scenario, hosts, s, faults);
        const b = try runOnce(scenario, hosts, s, faults);
        if (a != b) {
            std.debug.print("seed 0x{x}: trace hash {x} vs {x}\n", .{ s, a, b });
            return error.NotDeterministic;
        }
        if (first_hash) |h| {
            if (h != a) distinct = true;
        } else first_hash = a;
    }
    if (effect == .must_vary and n > 1 and !distinct) return error.SeedHasNoEffect;
}

pub fn runOnce(comptime scenario: fn (*World) anyerror!void, hosts: []const []const u8, s: u64, faults: World.Faults) !u64 {
    const w = try World.init(testing.allocator, .{ .seed = s, .hosts = hosts, .faults = faults });
    defer w.deinit();
    scenario(w) catch |err| {
        var buf: [4096]u8 = undefined;
        var fw: Io.Writer = .fixed(&buf);
        w.writeReport(&fw) catch {};
        std.debug.print("seed 0x{x}: {t}\n{s}\n", .{ s, err, fw.buffered() });
        return err;
    };
    return w.traceHash();
}
