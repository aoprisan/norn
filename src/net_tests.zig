//! M3 tests: TCP-like streams seen through plain `std.Io.net` code, partitions, crashes,
//! timeouts and swarm network faults. Every scenario goes through the determinism check.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const testing = std.testing;
const World = @import("World.zig");
const harness = @import("test_harness.zig");

const echo_port = 7;

fn connectTo(io: Io, host: []const u8, port: u16) !net.Stream {
    const name = try net.HostName.init(host);
    return name.connect(io, port, .{ .mode = .stream });
}

fn listenAny(io: Io, port: u16) !net.Server {
    const addr: net.IpAddress = .{ .ip4 = .unspecified(port) };
    return addr.listen(io, .{});
}

fn pattern(id: usize, i: usize) u8 {
    return @truncate(i *% 7 +% id *% 13);
}

fn readSome(io: Io, s: net.Stream, buf: []u8) !usize {
    var vec = [_][]u8{buf};
    return s.read(io, &vec);
}

fn writeAll(io: Io, s: net.Stream, bytes: []const u8) !void {
    var wbuf: [512]u8 = undefined;
    var w = s.writer(io, &wbuf);
    w.interface.writeAll(bytes) catch return w.err.?;
    w.interface.flush() catch return w.err.?;
}

/// Echoes until the client half-closes, then closes.
fn echoConn(io: Io, s: net.Stream) anyerror!void {
    defer s.close(io);
    var buf: [3000]u8 = undefined;
    while (true) {
        const n = try readSome(io, s, &buf);
        if (n == 0) return;
        try writeAll(io, s, buf[0..n]);
    }
}

// ---------------------------------------------------------------------------------------

const Echo = struct {
    const clients = 3;
    // Bigger than the window: the client must read while it writes, as with real TCP.
    const payload = 100_000;
    var done: u32 = 0;

    fn server(io: Io) anyerror!void {
        var srv = try listenAny(io, echo_port);
        defer srv.deinit(io);
        var conns: [clients]Io.Future(anyerror!void) = undefined;
        for (&conns) |*c| c.* = try io.concurrent(echoConn, .{ io, try srv.accept(io) });
        for (&conns) |*c| try c.await(io);
    }

    fn sender(io: Io, s: net.Stream, id: usize) anyerror!void {
        var chunk: [1500]u8 = undefined;
        var sent: usize = 0;
        while (sent < payload) {
            const n = @min(chunk.len, payload - sent);
            for (chunk[0..n], sent..) |*b, i| b.* = pattern(id, i);
            try writeAll(io, s, chunk[0..n]);
            sent += n;
        }
        try s.shutdown(io, .send);
    }

    fn client(io: Io, id: usize) anyerror!void {
        const s = try connectTo(io, "srv", echo_port);
        defer s.close(io);
        var send = try io.concurrent(sender, .{ io, s, id });
        defer send.cancel(io) catch {};
        var got: usize = 0;
        var buf: [2048]u8 = undefined;
        while (true) {
            const n = try readSome(io, s, &buf);
            if (n == 0) break;
            for (buf[0..n], got..) |b, i| if (b != pattern(id, i)) return error.Corrupted;
            got += n;
        }
        try send.await(io);
        if (got != payload) return error.ShortEcho;
        done += 1;
    }

    fn scenario(w: *World) !void {
        done = 0;
        try w.spawn("srv", server, .{w.io("srv")});
        try w.spawn("c1", client, .{ w.io("c1"), 1 });
        try w.spawn("c2", client, .{ w.io("c2"), 2 });
        try w.spawn("c2", client, .{ w.io("c2"), 3 });
        try w.runUntil(finished, .fromSeconds(60));
    }

    fn finished() bool {
        return done == clients;
    }
};

const echo_hosts: []const []const u8 = &.{ "srv", "c1", "c2" };

test "echo over streams bigger than the window, three clients" {
    try harness.expectDeterministic(Echo.scenario, echo_hosts, harness.determinism_seeds, .must_vary);
}

// ---------------------------------------------------------------------------------------

test "connect errors: refused, unknown name, unreachable address, address in use" {
    const S = struct {
        var finished = false;
        fn main(io: Io) !void {
            try testing.expectError(error.ConnectionRefused, connectTo(io, "b", 99));
            try testing.expectError(error.UnknownHostName, connectTo(io, "nowhere", 99));
            const far: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 10, 0, 9, 9 }, .port = 1 } };
            try testing.expectError(error.HostUnreachable, far.connect(io, .{ .mode = .stream }));
            var srv = try listenAny(io, 5);
            defer srv.deinit(io);
            try testing.expectError(error.AddressInUse, listenAny(io, 5));
            // Ephemeral port, then connect to it over loopback.
            var eph = try listenAny(io, 0);
            defer eph.deinit(io);
            const port = eph.socket.address.getPort();
            try testing.expect(port != 0);
            const c = try connectTo(io, "localhost", port);
            defer c.close(io);
            const s = try eph.accept(io);
            defer s.close(io);
            finished = true;
        }
        fn scenario(w: *World) !void {
            finished = false;
            try w.spawn("a", main, .{w.io("a")});
            try w.runFor(.fromSeconds(5));
            if (!finished) return error.NotFinished;
        }
    };
    try harness.expectDeterministic(S.scenario, &.{ "a", "b" }, harness.determinism_seeds, .may_be_constant);
}

// ---------------------------------------------------------------------------------------

/// A client pings once a second over one connection. The scenario cuts it off from the
/// server; with `heal_after` short the connection survives, with it long it times out.
const Partition = struct {
    var pongs: u32 = 0;
    var outcome: ?anyerror = null;

    fn server(io: Io) anyerror!void {
        var srv = try listenAny(io, echo_port);
        defer srv.deinit(io);
        try echoConn(io, try srv.accept(io));
    }

    fn client(io: Io) anyerror!void {
        const s = try connectTo(io, "srv", echo_port);
        defer s.close(io);
        var buf: [4]u8 = undefined;
        while (true) {
            writeAll(io, s, "ping") catch |err| {
                outcome = err;
                return;
            };
            var got: usize = 0;
            while (got < 4) {
                const n = readSome(io, s, buf[got..]) catch |err| {
                    outcome = err;
                    return;
                };
                if (n == 0) return error.UnexpectedEof;
                got += n;
            }
            try testing.expectEqualStrings("ping", &buf);
            pongs += 1;
            try io.sleep(.fromSeconds(1), .awake);
        }
    }

    fn run(w: *World, heal_after: Io.Duration) !void {
        pongs = 0;
        outcome = null;
        try w.spawn("srv", server, .{w.io("srv")});
        try w.spawn("cl", client, .{w.io("cl")});
        try w.runFor(.fromSeconds(3));
        if (pongs < 2) return error.NoTrafficBeforePartition;
        try w.partition(&.{"cl"}, &.{"srv"});
        try w.runFor(heal_after);
        const before = pongs;
        w.heal();
        try w.runFor(.fromSeconds(5));
        if (outcome == null and pongs == before) return error.NoTrafficAfterHeal;
    }

    fn survives(w: *World) !void {
        try run(w, .fromSeconds(4));
        if (outcome) |err| return err;
    }

    fn timesOut(w: *World) !void {
        try run(w, .fromSeconds(20));
        if (outcome == null or outcome.? != error.ConnectionTimedOut) return error.ExpectedTimeout;
    }
};

test "a short partition only delays a connection" {
    try harness.expectDeterministic(Partition.survives, &.{ "srv", "cl" }, harness.determinism_seeds, .must_vary);
}

test "a long partition times a connection out" {
    try harness.expectDeterministic(Partition.timesOut, &.{ "srv", "cl" }, harness.determinism_seeds, .must_vary);
}

// ---------------------------------------------------------------------------------------

/// Two clients ping a server. Both are cut off; `unpartition` lets one back in. The other
/// stays cut off.
const Unpartition = struct {
    var pongs: [2]u32 = .{ 0, 0 };

    fn server(io: Io) anyerror!void {
        var srv = try listenAny(io, echo_port);
        defer srv.deinit(io);
        while (true) {
            const s = try srv.accept(io);
            _ = try io.concurrent(echoConn, .{ io, s });
        }
    }

    fn client(io: Io, i: usize) anyerror!void {
        const s = try connectTo(io, "srv", echo_port);
        defer s.close(io);
        var buf: [4]u8 = undefined;
        while (true) {
            writeAll(io, s, "ping") catch return;
            var got: usize = 0;
            while (got < 4) {
                const n = readSome(io, s, buf[got..]) catch return;
                if (n == 0) return;
                got += n;
            }
            pongs[i] += 1;
            try io.sleep(.fromSeconds(1), .awake);
        }
    }

    fn scenario(w: *World) !void {
        pongs = .{ 0, 0 };
        try w.spawn("srv", server, .{w.io("srv")});
        try w.spawn("c1", client, .{ w.io("c1"), 0 });
        try w.spawn("c2", client, .{ w.io("c2"), 1 });
        try w.runFor(.fromSeconds(3));
        try w.partition(&.{ "c1", "c2" }, &.{"srv"});
        try w.runFor(.fromSeconds(2));
        const before = pongs;
        try w.unpartition(&.{"c1"}, &.{"srv"});
        try w.runFor(.fromSeconds(5));
        if (pongs[0] <= before[0]) return error.NoTrafficAfterUnpartition;
        if (pongs[1] != before[1]) return error.TrafficThroughPartition;
        if (w.net.reachable(2, 0)) return error.OtherCutRemoved;
        if (!w.net.reachable(1, 0)) return error.CutStillThere;
    }
};

test "unpartition lifts one partition and leaves the others" {
    try harness.expectDeterministic(Unpartition.scenario, &.{ "srv", "c1", "c2" }, harness.determinism_seeds, .must_vary);
}

test "unpartition keeps swarm faults, heal ends them" {
    var any_faults = false;
    for (0..50) |i| {
        const w = try World.init(testing.allocator, .{ .seed = i + 1, .hosts = &.{ "a", "b" }, .faults = .swarm });
        defer w.deinit();
        try w.partition(&.{"a"}, &.{"b"});
        try w.unpartition(&.{"a"}, &.{"b"});
        try testing.expect(std.meta.eql(w.net.faults, w.drawn.net));
        if (!std.meta.eql(w.net.faults, @as(@TypeOf(w.net.faults), .{}))) any_faults = true;
        try testing.expectError(error.UnknownHost, w.unpartition(&.{"zz"}, &.{"b"}));
        w.heal();
        try testing.expect(std.meta.eql(w.net.faults, @as(@TypeOf(w.net.faults), .{})));
    }
    try testing.expect(any_faults);
}

/// Swarm weather and the scenario's cuts are separate layers over the same link: neither may
/// hide or end the other. `on_top` counts partitions made while weather already cut the link.
const WeatherLayers = struct {
    var on_top: u32 = 0;
    var under: u32 = 0;

    fn tick(io: Io) anyerror!void {
        while (true) try io.sleep(.fromMilliseconds(100), .awake);
    }

    fn weatherCut(w: *World) bool {
        for (w.net.cuts.items) |c| if (c.weather) return true;
        return false;
    }

    fn scenario(w: *World) !void {
        try w.spawn("a", tick, .{w.io("a")});
        try w.spawn("b", tick, .{w.io("b")});
        try w.runFor(.fromMilliseconds(@intCast(500 + w.seed() % 2000)));
        if (weatherCut(w)) on_top += 1;
        try w.partition(&.{"a"}, &.{"b"});
        try w.partition(&.{"b"}, &.{"a"}); // the same cut again: still one cut to remove
        for (0..100) |_| {
            try w.runFor(.fromMilliseconds(100));
            if (w.net.reachable(0, 1)) return error.PartitionLost;
        }
        if (weatherCut(w)) under += 1;
        try w.unpartition(&.{"a"}, &.{"b"});
        for (0..100) |_| {
            if (w.net.reachable(0, 1) == weatherCut(w)) return error.WrongLayer;
            try w.runFor(.fromMilliseconds(100));
        }
        w.heal();
        if (!w.net.reachable(0, 1)) return error.CutAfterHeal;
    }
};

test "a partition outlasts the swarm weather it was made in" {
    WeatherLayers.on_top = 0;
    WeatherLayers.under = 0;
    try harness.expectDeterministicFaults(WeatherLayers.scenario, &.{ "a", "b" }, harness.determinism_seeds, .must_vary, .swarm);
    try testing.expect(WeatherLayers.on_top > 0);
    try testing.expect(WeatherLayers.under > 0); // weather also starts behind a partition
}

test "a crashed and restarted server answers the old connection with a reset" {
    const S = struct {
        var outcome: ?anyerror = null;
        var connected = false;
        fn server(io: Io) anyerror!void {
            var srv = try listenAny(io, echo_port);
            defer srv.deinit(io);
            while (true) {
                const s = try srv.accept(io);
                _ = try io.concurrent(echoConn, .{ io, s });
            }
        }
        fn client(io: Io) anyerror!void {
            const s = try connectTo(io, "srv", echo_port);
            defer s.close(io);
            connected = true;
            try io.sleep(.fromSeconds(2), .awake);
            var buf: [8]u8 = undefined;
            writeAll(io, s, "hello") catch |err| {
                outcome = err;
                return;
            };
            _ = readSome(io, s, &buf) catch |err| {
                outcome = err;
                return;
            };
            return error.ReadAfterCrash;
        }
        fn scenario(w: *World) !void {
            outcome = null;
            connected = false;
            try w.spawn("srv", server, .{w.io("srv")});
            try w.spawn("cl", client, .{w.io("cl")});
            try w.runFor(.fromSeconds(1));
            if (!connected) return error.NotConnected;
            try w.crash("srv");
            try w.runFor(.fromSeconds(3)); // the client's write is held: srv is down
            if (outcome != null) return error.TooEarly;
            try w.restart("srv", server, .{w.io("srv")});
            try w.runFor(.fromSeconds(10));
            if (outcome == null or outcome.? != error.ConnectionResetByPeer) return error.ExpectedReset;
        }
    };
    try harness.expectDeterministic(S.scenario, &.{ "srv", "cl" }, harness.determinism_seeds, .must_vary);
}

// ---------------------------------------------------------------------------------------

test "socket pair, read timeout through operateTimeout, close gives EOF" {
    const S = struct {
        var finished = false;
        fn main(io: Io) !void {
            const pair = try net.Socket.createPair(io, .{});
            const a: net.Stream = .{ .socket = pair[0] };
            const b: net.Stream = .{ .socket = pair[1] };
            defer b.close(io);
            var buf: [16]u8 = undefined;
            var vec = [_][]u8{&buf};

            const start = io.vtable.now(io.userdata, .awake);
            try testing.expectError(error.Timeout, io.operateTimeout(.{ .net_read = .{
                .socket_handle = b.socket.handle,
                .data = &vec,
            } }, .{ .duration = .{ .raw = .fromMilliseconds(250), .clock = .awake } }));
            const waited = start.durationTo(io.vtable.now(io.userdata, .awake));
            try testing.expectEqual(250 * std.time.ns_per_ms, waited.nanoseconds);

            try writeAll(io, a, "abc");
            const r = try io.operateTimeout(.{ .net_read = .{
                .socket_handle = b.socket.handle,
                .data = &vec,
            } }, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
            try testing.expectEqualStrings("abc", buf[0..(try r.net_read).data_len]);

            a.close(io);
            try testing.expectEqual(0, try readSome(io, b, &buf));
            finished = true;
        }
        fn scenario(w: *World) !void {
            finished = false;
            try w.spawn("a", main, .{w.io("a")});
            try w.runFor(.fromSeconds(5));
            if (!finished) return error.NotFinished;
        }
    };
    try harness.expectDeterministic(S.scenario, &.{"a"}, harness.determinism_seeds, .may_be_constant);
}

// ---------------------------------------------------------------------------------------

/// Echo under swarm faults: a client may see a reset or a timeout, but never wrong bytes.
const Swarm = struct {
    var finished: u32 = 0;
    var failed: u32 = 0;

    fn server(io: Io) anyerror!void {
        var srv = try listenAny(io, echo_port);
        defer srv.deinit(io);
        while (true) {
            const s = try srv.accept(io);
            _ = try io.concurrent(serveOne, .{ io, s });
        }
    }

    fn serveOne(io: Io, s: net.Stream) void {
        echoConn(io, s) catch {};
    }

    fn client(io: Io, id: usize) anyerror!void {
        defer finished += 1;
        Echo.client(io, id) catch |err| switch (err) {
            error.ConnectionResetByPeer, error.ConnectionTimedOut, error.Timeout => failed += 1,
            else => return err,
        };
    }

    fn scenario(w: *World) !void {
        finished = 0;
        failed = 0;
        Echo.done = 0;
        try w.spawn("srv", server, .{w.io("srv")});
        for (0..4) |i| try w.spawn(if (i % 2 == 0) "c1" else "c2", client, .{ w.io(if (i % 2 == 0) "c1" else "c2"), i });
        try w.runUntil(allFinished, .fromSeconds(300));
    }

    fn allFinished() bool {
        return finished == 4;
    }
};

test "swarm network faults are deterministic and never corrupt a stream" {
    try harness.expectDeterministicFaults(Swarm.scenario, echo_hosts, harness.determinism_seeds, .must_vary, .swarm);
}

test "swarm network faults bite on some seeds and not on others" {
    const root = @import("root.zig");
    const seeds: root.Seeds = .{};
    var with_failures: u32 = 0;
    var clean: u32 = 0;
    for (0..harness.determinism_seeds) |i| {
        _ = try harness.runOnce(Swarm.scenario, echo_hosts, seeds.get(@intCast(i)), .swarm);
        if (Swarm.failed > 0) with_failures += 1 else clean += 1;
    }
    try testing.expect(with_failures > 0);
    try testing.expect(clean > 0);
}
