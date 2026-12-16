//! Behaviour and determinism tests for M1: tasks, cancelation, futex-based sync, virtual
//! time, stdio capture. Every scenario here is also run through `expectDeterministic`:
//! 200 seeds, each twice, all trace hashes must match.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const World = @import("World.zig");
const root = @import("root.zig");

const determinism_seeds = 200;

const SeedEffect = enum {
    /// Concurrent scenario: different seeds must give different schedules.
    must_vary,
    /// Single-task scenario: there is nothing to schedule, so the trace may not vary.
    may_be_constant,
};

/// Runs `scenario` for `n` seeds, twice each. Same seed must give the same trace hash.
fn expectDeterministic(
    comptime scenario: fn (*World) anyerror!void,
    hosts: []const []const u8,
    n: u32,
    effect: SeedEffect,
) !void {
    const seeds: root.Seeds = .{};
    var distinct = false;
    var first_hash: ?u64 = null;
    for (0..n) |i| {
        const s = seeds.get(@intCast(i));
        const a = try runOnce(scenario, hosts, s);
        const b = try runOnce(scenario, hosts, s);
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

fn runOnce(comptime scenario: fn (*World) anyerror!void, hosts: []const []const u8, s: u64) !u64 {
    const w = try World.init(testing.allocator, .{ .seed = s, .hosts = hosts });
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

const one_host: []const []const u8 = &.{"a"};

// ---------------------------------------------------------------------------------------

const AsyncAwait = struct {
    fn square(io: Io, x: u64) u64 {
        io.sleep(.fromMilliseconds(@intCast(x)), .awake) catch {};
        return x * x;
    }

    fn main(io: Io) !void {
        var futures: [8]Io.Future(u64) = undefined;
        for (&futures, 0..) |*f, i| f.* = io.async(square, .{ io, i });
        var sum: u64 = 0;
        for (&futures) |*f| sum += f.await(io);
        if (sum != 140) return error.WrongSum;
    }

    fn scenario(w: *World) !void {
        try w.spawn("a", main, .{w.io("a")});
        try w.runUntil(done, .fromSeconds(10));
    }

    fn done(w: *World) bool {
        return w.live.items.len == 0;
    }
};

test "async/await returns results" {
    _ = try runOnce(AsyncAwait.scenario, one_host, 1);
    try expectDeterministic(AsyncAwait.scenario, one_host, determinism_seeds, .must_vary);
}

// ---------------------------------------------------------------------------------------

const VirtualTime = struct {
    var observed: Io.Duration = .zero;

    fn main(io: Io) !void {
        const t0 = Io.Clock.awake.now(io);
        try io.sleep(.fromSeconds(1800), .awake);
        observed = t0.durationTo(Io.Clock.awake.now(io));
    }

    fn scenario(w: *World) !void {
        try w.spawn("a", main, .{w.io("a")});
        try w.runFor(.fromSeconds(3000));
    }
};

test "sleep advances virtual time exactly and instantly" {
    _ = try runOnce(VirtualTime.scenario, one_host, 7);
    try testing.expectEqual(@as(i96, 1800 * std.time.ns_per_s), VirtualTime.observed.nanoseconds);
    try expectDeterministic(VirtualTime.scenario, one_host, determinism_seeds, .may_be_constant);
}

test "clocks start at seeded origins" {
    const w = try World.init(testing.allocator, .{ .seed = 5, .hosts = one_host });
    defer w.deinit();
    const io = w.io("a");
    const real = Io.Clock.real.now(io).toSeconds();
    try testing.expect(real >= 1_577_836_800 and real < 1_577_836_800 + 11 * 365 * 24 * 3600);
    try testing.expect(Io.Clock.awake.now(io).nanoseconds > 0);
    try testing.expect(Io.Clock.boot.now(io).nanoseconds >= Io.Clock.awake.now(io).nanoseconds);

    const w2 = try World.init(testing.allocator, .{ .seed = 6, .hosts = one_host });
    defer w2.deinit();
    try testing.expect(Io.Clock.real.now(w2.io("a")).nanoseconds != Io.Clock.real.now(io).nanoseconds);
}

// ---------------------------------------------------------------------------------------

/// Increment a counter with a scheduling point between the read and the write.
const Counter = struct {
    var value: u32 = 0;
    var mutex: Io.Mutex = .init;
    var use_mutex = true;

    fn worker(io: Io) !void {
        for (0..5) |_| {
            if (use_mutex) try mutex.lock(io);
            defer if (use_mutex) mutex.unlock(io);
            const v = value;
            try io.checkCancel(); // a scheduling point
            value = v + 1;
        }
    }

    fn main(io: Io) !void {
        var group: Io.Group = .init;
        for (0..4) |_| group.async(io, worker, .{io});
        try group.await(io);
    }

    fn scenario(w: *World) !void {
        value = 0;
        mutex = .init;
        try w.spawn("a", main, .{w.io("a")});
        try w.runFor(.fromSeconds(1));
    }
};

test "mutex keeps a read-modify-write atomic across scheduling points" {
    Counter.use_mutex = true;
    for (0..50) |i| {
        _ = try runOnce(Counter.scenario, one_host, root.Seeds.get(.{}, @intCast(i)));
        try testing.expectEqual(@as(u32, 20), Counter.value);
    }
    try expectDeterministic(Counter.scenario, one_host, determinism_seeds, .must_vary);
}

test "without the mutex, some seeds lose updates (interleavings are explored)" {
    Counter.use_mutex = false;
    defer Counter.use_mutex = true;
    var lost: u32 = 0;
    for (0..50) |i| {
        _ = try runOnce(Counter.scenario, one_host, root.Seeds.get(.{}, @intCast(i)));
        if (Counter.value != 20) lost += 1;
    }
    try testing.expect(lost > 0);
    try testing.expect(lost < 50);
}

// ---------------------------------------------------------------------------------------

const ProducerConsumer = struct {
    var received: [32]u32 = undefined;
    var count: usize = 0;

    fn producer(io: Io, q: *Io.Queue(u32)) !void {
        for (0..32) |i| {
            try q.putOne(io, @intCast(i));
            if (i % 5 == 0) try io.sleep(.fromMicroseconds(10), .awake);
        }
        q.close(io);
    }

    fn consumer(io: Io, q: *Io.Queue(u32)) !void {
        while (q.getOne(io)) |v| {
            received[count] = v;
            count += 1;
        } else |err| switch (err) {
            error.Closed => {},
            error.Canceled => return err,
        }
    }

    fn main(io: Io) !void {
        var buf: [4]u32 = undefined;
        var q: Io.Queue(u32) = .init(&buf);
        var c = io.async(consumer, .{ io, &q });
        var p = io.async(producer, .{ io, &q });
        try p.await(io);
        try c.await(io);
    }

    fn scenario(w: *World) !void {
        count = 0;
        try w.spawn("a", main, .{w.io("a")});
        try w.runFor(.fromSeconds(1));
    }
};

test "queue delivers every item in order" {
    for (0..20) |i| {
        _ = try runOnce(ProducerConsumer.scenario, one_host, root.Seeds.get(.{}, @intCast(i)));
        try testing.expectEqual(@as(usize, 32), ProducerConsumer.count);
        for (ProducerConsumer.received, 0..) |v, k| try testing.expectEqual(@as(u32, @intCast(k)), v);
    }
    try expectDeterministic(ProducerConsumer.scenario, one_host, determinism_seeds, .must_vary);
}

// ---------------------------------------------------------------------------------------

const Cancelation = struct {
    var result: ?anyerror = null;
    var after_cancel_ok = false;

    fn sleeper(io: Io) !void {
        try Io.Timeout.sleep(.none, io); // forever, until canceled
    }

    fn protected(io: Io) !void {
        const old = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old);
        // Not a cancelation point while blocked: the sleep completes.
        io.sleep(.fromMilliseconds(5), .awake) catch |e| switch (e) {
            error.Canceled => unreachable,
        };
        after_cancel_ok = true;
    }

    fn main(io: Io) !void {
        var f = io.async(sleeper, .{io});
        try io.sleep(.fromSeconds(1), .awake);
        result = if (f.cancel(io)) |_| null else |e| e;

        var g = io.async(protected, .{io});
        try io.sleep(.fromMilliseconds(1), .awake);
        g.cancel(io) catch {};
    }

    fn scenario(w: *World) !void {
        result = null;
        after_cancel_ok = false;
        try w.spawn("a", main, .{w.io("a")});
        try w.runFor(.fromSeconds(5));
    }
};

test "cancel interrupts a blocked task; protection defers it" {
    _ = try runOnce(Cancelation.scenario, one_host, 3);
    try testing.expectEqual(@as(?anyerror, error.Canceled), Cancelation.result);
    try testing.expect(Cancelation.after_cancel_ok);
    try expectDeterministic(Cancelation.scenario, one_host, determinism_seeds, .must_vary);
}

// ---------------------------------------------------------------------------------------

const GroupCancel = struct {
    var finished: u32 = 0;
    var canceled: u32 = 0;

    fn member(io: Io, ms: u32) Io.Cancelable!void {
        io.sleep(.fromMilliseconds(ms), .awake) catch |e| {
            canceled += 1;
            return e;
        };
        finished += 1;
    }

    fn main(io: Io) !void {
        var group: Io.Group = .init;
        group.async(io, member, .{ io, 1 });
        group.async(io, member, .{ io, 2 });
        group.async(io, member, .{ io, 10_000 });
        try io.sleep(.fromMilliseconds(100), .awake);
        group.cancel(io);
    }

    fn scenario(w: *World) !void {
        finished = 0;
        canceled = 0;
        try w.spawn("a", main, .{w.io("a")});
        try w.runFor(.fromSeconds(60));
    }
};

test "group cancel stops the remaining members and waits for them" {
    _ = try runOnce(GroupCancel.scenario, one_host, 9);
    try testing.expectEqual(@as(u32, 2), GroupCancel.finished);
    try testing.expectEqual(@as(u32, 1), GroupCancel.canceled);
    try expectDeterministic(GroupCancel.scenario, one_host, determinism_seeds, .must_vary);
}

// ---------------------------------------------------------------------------------------

const EventTimeout = struct {
    var outcome: ?anyerror = null;
    var event: Io.Event = .unset;

    fn waiter(io: Io) !void {
        event.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |e| {
            outcome = e;
            return;
        };
        outcome = null;
    }

    fn scenario(w: *World) !void {
        outcome = null;
        event = .unset;
        try w.spawn("a", waiter, .{w.io("a")});
        try w.runFor(.fromSeconds(1));
    }
};

test "timeouts fire in virtual time" {
    _ = try runOnce(EventTimeout.scenario, one_host, 11);
    try testing.expectEqual(@as(?anyerror, error.Timeout), EventTimeout.outcome);
    try expectDeterministic(EventTimeout.scenario, one_host, determinism_seeds, .may_be_constant);
}

// ---------------------------------------------------------------------------------------

const Deadlock = struct {
    var event: Io.Event = .unset;
    fn waiter(io: Io) !void {
        try event.wait(io);
    }
    fn never() bool {
        return false;
    }
    fn scenario(w: *World) !void {
        event = .unset;
        try w.spawn("a", waiter, .{w.io("a")});
        try w.runUntil(never, .fromSeconds(10));
    }
};

test "runUntil reports a deadlock" {
    const w = try World.init(testing.allocator, .{ .hosts = one_host });
    defer w.deinit();
    try testing.expectError(error.Deadlock, Deadlock.scenario(w));
}

test "a failing task fails the run" {
    const S = struct {
        fn bad(io: Io) !void {
            try io.sleep(.fromMilliseconds(1), .awake);
            return error.Boom;
        }
    };
    const w = try World.init(testing.allocator, .{ .hosts = one_host });
    defer w.deinit();
    try w.spawn("a", S.bad, .{w.io("a")});
    try testing.expectError(error.TaskFailed, w.runFor(.fromSeconds(1)));
}

test "step limit catches livelock" {
    const S = struct {
        fn spin(io: Io) !void {
            while (true) try io.checkCancel();
        }
    };
    const w = try World.init(testing.allocator, .{ .hosts = one_host, .max_steps = 1000 });
    defer w.deinit();
    try w.spawn("a", S.spin, .{w.io("a")});
    try testing.expectError(error.StepLimitExceeded, w.runFor(.fromSeconds(1)));
}

// ---------------------------------------------------------------------------------------

const Stdout = struct {
    fn main(io: Io, name: []const u8) !void {
        var buf: [64]u8 = undefined;
        var fw = Io.File.stdout().writer(io, &buf);
        try fw.interface.print("hello from {s}\n", .{name});
        try fw.interface.flush();

        var ebuf: [64]u8 = undefined;
        const stderr = try io.lockStderr(&ebuf, null);
        defer io.unlockStderr();
        try stderr.file_writer.interface.writeAll("warn\n");
    }

    fn scenario(w: *World) !void {
        try w.spawn("a", main, .{ w.io("a"), "a" });
        try w.spawn("b", main, .{ w.io("b"), "b" });
        try w.runFor(.fromSeconds(1));
    }
};

test "stdout and stderr are captured per host" {
    const hosts: []const []const u8 = &.{ "a", "b" };
    const w = try World.init(testing.allocator, .{ .hosts = hosts });
    defer w.deinit();
    try Stdout.scenario(w);
    try testing.expectEqualStrings("hello from a\n", w.hosts[0].stdout.items);
    try testing.expectEqualStrings("hello from b\n", w.hosts[1].stdout.items);
    try testing.expectEqualStrings("warn\n", w.hosts[1].stderr.items);
    try expectDeterministic(Stdout.scenario, hosts, determinism_seeds, .must_vary);
}

// ---------------------------------------------------------------------------------------

const RandomBytes = struct {
    var bytes: [16]u8 = undefined;
    fn main(io: Io) !void {
        io.random(&bytes);
    }
    fn scenario(w: *World) !void {
        try w.spawn("a", main, .{w.io("a")});
        try w.runFor(.fromSeconds(1));
    }
};

test "randomness is seeded" {
    _ = try runOnce(RandomBytes.scenario, one_host, 21);
    const first = RandomBytes.bytes;
    _ = try runOnce(RandomBytes.scenario, one_host, 21);
    try testing.expectEqualSlices(u8, &first, &RandomBytes.bytes);
    _ = try runOnce(RandomBytes.scenario, one_host, 22);
    try testing.expect(!std.mem.eql(u8, &first, &RandomBytes.bytes));
}

// ---------------------------------------------------------------------------------------

/// An unchanged `main(std.process.Init)` started inside a simulated host.
const JuicyMain = struct {
    fn appMain(init: std.process.Init) !void {
        const io = init.io;
        const args = try init.minimal.args.toSlice(init.arena.allocator());
        var buf: [128]u8 = undefined;
        var fw = Io.File.stdout().writer(io, &buf);
        const t0 = Io.Clock.awake.now(io);
        try io.sleep(.fromSeconds(5), .awake);
        try fw.interface.print("{s}: slept {f}\n", .{ args[0], t0.durationTo(Io.Clock.awake.now(io)) });
        try fw.interface.flush();
    }

    fn runMain(io: Io, gpa: std.mem.Allocator) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var environ_map: std.process.Environ.Map = .init(gpa);
        defer environ_map.deinit();
        const argv: []const [*:0]const u8 = &.{"app"};
        try appMain(.{
            .minimal = .{ .args = .{ .vector = argv }, .environ = .empty },
            .arena = &arena,
            .gpa = gpa,
            .io = io,
            .environ_map = &environ_map,
            .preopens = .empty,
        });
    }
};

test "an unchanged juicy main runs on a simulated host" {
    const w = try World.init(testing.allocator, .{ .hosts = one_host });
    defer w.deinit();
    try w.spawn("a", JuicyMain.runMain, .{ w.io("a"), testing.allocator });
    try w.runFor(.fromSeconds(10));
    try testing.expectEqualStrings("app: slept 5s\n", w.hosts[0].stdout.items);
}

test "norn.run passes when every seed passes" {
    try root.run(.{
        .gpa = testing.allocator,
        .seeds = .{ .count = 20 },
        .hosts = one_host,
    }, AsyncAwait.scenario);
}

// ---------------------------------------------------------------------------------------

/// `Io.Select` is plain std code on top of groups and queues: the first of two racing
/// tasks wins, the other is canceled.
const SelectRace = struct {
    var winner: ?u8 = null;
    var loser_canceled = false;

    const U = union(enum) { fast: Io.Cancelable!u8, slow: Io.Cancelable!u8 };

    fn after(io: Io, ms: u32, id: u8) Io.Cancelable!u8 {
        io.sleep(.fromMilliseconds(ms), .awake) catch |e| {
            loser_canceled = true;
            return e;
        };
        return id;
    }

    fn main(io: Io) !void {
        var buf: [2]U = undefined;
        var s: Io.Select(U) = .init(io, &buf);
        s.async(.fast, after, .{ io, 10, 1 });
        s.async(.slow, after, .{ io, 1000, 2 });
        const first = try s.await();
        winner = switch (first) {
            .fast, .slow => |r| try r,
        };
        _ = s.cancel();
    }

    fn scenario(w: *World) !void {
        winner = null;
        loser_canceled = false;
        try w.spawn("a", main, .{w.io("a")});
        try w.runFor(.fromSeconds(5));
    }
};

test "select returns the first result and cancels the rest" {
    _ = try runOnce(SelectRace.scenario, one_host, 4);
    try testing.expectEqual(@as(?u8, 1), SelectRace.winner);
    try testing.expect(SelectRace.loser_canceled);
    try expectDeterministic(SelectRace.scenario, one_host, determinism_seeds, .must_vary);
}

test "recancel re-arms a delivered cancelation" {
    const S = struct {
        var second: ?anyerror = null;
        fn victim(io: Io) !void {
            Io.Timeout.sleep(.none, io) catch |e| switch (e) {
                error.Canceled => {
                    io.recancel();
                    second = if (io.checkCancel()) |_| null else |e2| e2;
                    return;
                },
            };
        }
        fn main(io: Io) !void {
            var f = io.async(victim, .{io});
            try io.sleep(.fromMilliseconds(1), .awake);
            f.cancel(io) catch {};
        }
    };
    const w = try World.init(testing.allocator, .{ .hosts = one_host });
    defer w.deinit();
    try w.spawn("a", S.main, .{w.io("a")});
    try w.runFor(.fromSeconds(1));
    try testing.expectEqual(@as(?anyerror, error.Canceled), S.second);
}

/// The awaiter of a group is canceled while members are still running; members react to
/// the cancelation immediately, so the group may finish before the awaiter runs again.
const GroupAwaitCanceled = struct {
    var outcome: ?anyerror = null;
    var members_canceled: u32 = 0;

    fn member(io: Io) Io.Cancelable!void {
        io.sleep(.fromSeconds(100), .awake) catch |e| {
            members_canceled += 1;
            return e;
        };
    }

    fn awaiter(io: Io) !void {
        var group: Io.Group = .init;
        for (0..3) |_| group.async(io, member, .{io});
        outcome = if (group.await(io)) |_| null else |e| e;
    }

    fn main(io: Io) !void {
        var f = io.async(awaiter, .{io});
        try io.sleep(.fromMilliseconds(1), .awake);
        f.cancel(io) catch {};
    }

    fn scenario(w: *World) !void {
        outcome = null;
        members_canceled = 0;
        try w.spawn("a", main, .{w.io("a")});
        try w.runFor(.fromSeconds(5));
        const canceled = if (outcome) |e| e == error.Canceled else false;
        if (!canceled or members_canceled != 3) return error.WrongOutcome;
    }
};

test "canceling a group awaiter cancels the members, then reports Canceled" {
    try expectDeterministic(GroupAwaitCanceled.scenario, one_host, determinism_seeds, .must_vary);
}

// Members finish in the same instant the awaiter is canceled. Once a cancel woke the
// awaiter, the last member's finish woke it a second time and it read the freed group.
const GroupAwaitCancelRace = struct {
    var outcome: ?anyerror = null;

    fn member(io: Io) void {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }

    fn awaiter(io: Io) !void {
        var group: Io.Group = .init;
        for (0..3) |_| group.async(io, member, .{io});
        outcome = if (group.await(io)) |_| null else |e| e;
    }

    fn main(io: Io) !void {
        var f = io.async(awaiter, .{io});
        try io.sleep(.fromMilliseconds(1), .awake);
        f.cancel(io) catch {};
    }

    fn scenario(w: *World) !void {
        outcome = null;
        try w.spawn("a", main, .{w.io("a")});
        try w.runFor(.fromSeconds(1));
        // Either result is valid; the group must simply be awaited exactly once.
        if (outcome) |e| if (e != error.Canceled) return error.WrongOutcome;
    }
};

test "a group awaiter canceled while its members finish is woken once" {
    try expectDeterministic(GroupAwaitCancelRace.scenario, one_host, determinism_seeds, .must_vary);
}
