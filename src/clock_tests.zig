//! Per-host clock skew (M6): offsets, rate error and real-clock steps.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const World = @import("World.zig");

const harness = @import("test_harness.zig");

const three_hosts: []const []const u8 = &.{ "a", "b", "c" };

const Watcher = struct {
    var real_went_back: u32 = 0;

    /// Reads the clocks between short random sleeps and checks what the host must be able
    /// to rely on, skewed or not.
    fn main(io: Io) !void {
        var buf: [64]u8 = undefined;
        var out = Io.File.stdout().writer(io, &buf);
        var last_awake = Io.Clock.awake.now(io);
        var last_boot = Io.Clock.boot.now(io);
        var last_real = Io.Clock.real.now(io);
        for (0..400) |_| {
            var r: [2]u8 = undefined;
            io.random(&r);
            const d: Io.Duration = .fromMicroseconds(@as(i64, std.mem.readInt(u16, &r, .little)) * 8);
            try io.sleep(d, .awake);
            const awake = Io.Clock.awake.now(io);
            const boot = Io.Clock.boot.now(io);
            const real = Io.Clock.real.now(io);
            if (last_awake.durationTo(awake).nanoseconds < d.nanoseconds) return error.SleptShort;
            if (boot.nanoseconds < last_boot.nanoseconds) return error.BootClockWentBack;
            if (real.nanoseconds < last_real.nanoseconds) real_went_back += 1;
            last_awake = awake;
            last_boot = boot;
            last_real = real;
            // Readings go into the trace hash through the output.
            out.interface.print("{d} {d}\n", .{ real.nanoseconds, awake.nanoseconds }) catch return out.err.?;
        }
        out.interface.flush() catch return out.err.?;
    }

    fn deadlines(io: Io) !void {
        for (0..50) |i| {
            const target = Io.Clock.awake.now(io).addDuration(.fromMilliseconds(@intCast(37 * i + 1)));
            const timeout: Io.Timeout = .{ .deadline = .{ .raw = target, .clock = .awake } };
            try timeout.sleep(io);
            if (Io.Clock.awake.now(io).nanoseconds < target.nanoseconds) return error.WokeEarly;
        }
    }

    fn scenario(w: *World) !void {
        for (three_hosts) |h| {
            try w.spawn(h, main, .{w.io(h)});
            try w.spawn(h, deadlines, .{w.io(h)});
        }
        try w.runUntil(done, .fromSeconds(600));
    }

    fn done(w: *World) bool {
        return w.live.items.len == 0;
    }
};

test "skewed clocks: monotonic never goes back, sleeps never come up short, deterministic" {
    Watcher.real_went_back = 0;
    try harness.expectDeterministicWith(Watcher.scenario, .{ .hosts = three_hosts, .clock_skew = true }, harness.determinism_seeds, .must_vary);
    // About 270s per run and a step every 10..60s of up to 100ms: some steps go backwards
    // past the time slept since the last reading.
    try testing.expect(Watcher.real_went_back > 0);
}

test "without skew the real clock never goes back" {
    Watcher.real_went_back = 0;
    try harness.expectDeterministicWith(Watcher.scenario, .{ .hosts = three_hosts }, 20, .must_vary);
    try testing.expectEqual(@as(u32, 0), Watcher.real_went_back);
}

test "hosts disagree on the time with skew, and agree without" {
    for ([_]bool{ false, true }) |skew| {
        var differ: u32 = 0;
        var rate_seen = false;
        for (1..50) |s| {
            const w = try World.init(testing.allocator, .{ .seed = s, .hosts = three_hosts, .clock_skew = skew });
            defer w.deinit();
            const a0 = Io.Clock.awake.now(w.io("a"));
            const ra = Io.Clock.real.now(w.io("a")).nanoseconds;
            const rb = Io.Clock.real.now(w.io("b")).nanoseconds;
            if (ra != rb) differ += 1;
            try w.runFor(.fromSeconds(100));
            // Rate error is at most 200ppm: 20ms over 100s.
            const elapsed = a0.durationTo(Io.Clock.awake.now(w.io("a"))).nanoseconds;
            const err = elapsed - 100 * std.time.ns_per_s;
            try testing.expect(@abs(err) <= 20 * std.time.ns_per_ms);
            if (err != 0) rate_seen = true;
        }
        try testing.expectEqual(skew, differ > 0);
        try testing.expectEqual(skew, rate_seen);
    }
}

test "the same seed reads different clocks with skew on" {
    const a = try harness.runOnceWith(Watcher.scenario, .{ .seed = 3, .hosts = three_hosts });
    const b = try harness.runOnceWith(Watcher.scenario, .{ .seed = 3, .hosts = three_hosts, .clock_skew = true });
    try testing.expect(a != b);
}
