//! M6 tests: datagram sockets through plain `std.Io.net` code. Lost, duplicated and
//! reordered datagrams, partitions, unbound ports, full queues, crashes.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const testing = std.testing;
const World = @import("World.zig");
const harness = @import("test_harness.zig");

const hosts: []const []const u8 = &.{ "srv", "cli" };
const port = 9000;

fn bindAny(io: Io, p: u16) !net.Socket {
    const addr: net.IpAddress = .{ .ip4 = .unspecified(p) };
    return addr.bind(io, .{ .mode = .dgram, .protocol = .udp });
}

fn srvAddr() net.IpAddress {
    return .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 1 }, .port = port } };
}

/// Answers each request with the same bytes, back to the sender.
fn echoServer(io: Io) !void {
    const s = try bindAny(io, port);
    defer s.close(io);
    var buf: [2048]u8 = undefined;
    while (true) {
        const m = try s.receive(io, &buf);
        try s.send(io, &m.from, m.data);
    }
}

/// Request-reply with retries: the client numbers its requests and waits for the reply
/// to each, resending after a timeout. Counts what the network did to it.
const PingPong = struct {
    const requests = 100;
    var replies: u32 = 0;
    var resends: u32 = 0;
    var stale: u32 = 0;
    var out_of_order: u32 = 0;
    var finished = false;

    fn client(io: Io) !void {
        const s = try bindAny(io, 0);
        defer s.close(io);
        const to = srvAddr();
        var buf: [64]u8 = undefined;
        for (0..requests) |i| {
            var req: [16]u8 = undefined;
            std.mem.writeInt(u64, req[0..8], i, .little);
            std.mem.writeInt(u64, req[8..16], i *% 0x9e3779b97f4a7c15, .little);
            try s.send(io, &to, &req);
            while (true) {
                const m = s.receiveTimeout(io, &buf, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => {
                        resends += 1;
                        try s.send(io, &to, &req);
                        continue;
                    },
                    else => return err,
                };
                if (m.data.len != 16 or m.flags.trunc) return error.BadReply;
                if (!m.from.eql(&to)) return error.WrongSender;
                const n = std.mem.readInt(u64, m.data[0..8], .little);
                if (std.mem.readInt(u64, m.data[8..16], .little) != n *% 0x9e3779b97f4a7c15) return error.CorruptReply;
                if (n < i) {
                    stale += 1; // a duplicate, or the answer to a resend
                    continue;
                }
                if (n > i) return error.ReplyFromTheFuture;
                replies += 1;
                break;
            }
        }
        finished = true;
    }

    /// Fires a burst without waiting: with one latency drawn per datagram, some arrive
    /// out of order even without faults.
    fn burst(io: Io) !void {
        const s = try bindAny(io, 0);
        defer s.close(io);
        const to: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 1 }, .port = port + 1 } };
        for (0..20) |i| try s.send(io, &to, &.{@intCast(i)});
    }

    fn sink(io: Io) !void {
        const s = try bindAny(io, port + 1);
        defer s.close(io);
        var buf: [8]u8 = undefined;
        var last: u8 = 0;
        for (0..20) |i| {
            const m = try s.receive(io, &buf);
            if (i > 0 and m.data[0] < last) out_of_order += 1;
            last = m.data[0];
        }
    }

    fn reset() void {
        replies = 0;
        resends = 0;
        stale = 0;
        finished = false;
    }

    fn scenario(w: *World) !void {
        reset();
        try w.spawn("srv", echoServer, .{w.io("srv")});
        try w.spawn("cli", client, .{w.io("cli")});
        try w.runUntil(done, .fromSeconds(120));
    }

    fn done() bool {
        return finished;
    }

    fn burstScenario(w: *World) !void {
        try w.spawn("srv", sink, .{w.io("srv")});
        try w.runFor(.fromMilliseconds(1));
        try w.spawn("cli", burst, .{w.io("cli")});
        try w.runFor(.fromSeconds(1));
    }
};

test "datagrams: request-reply without faults loses nothing, deterministic" {
    try harness.expectDeterministic(PingPong.scenario, hosts, harness.determinism_seeds, .must_vary);
    _ = try harness.runOnce(PingPong.scenario, hosts, 1, .none);
    try testing.expectEqual(@as(u32, PingPong.requests), PingPong.replies);
    try testing.expectEqual(@as(u32, 0), PingPong.resends);
}

test "datagrams: one latency each, so a burst arrives out of order" {
    PingPong.out_of_order = 0;
    try harness.expectDeterministic(PingPong.burstScenario, hosts, 20, .must_vary);
    try testing.expect(PingPong.out_of_order > 0);
}

test "datagrams under swarm: lost and duplicated, never corrupt, deterministic" {
    var lost_seen = false;
    var dup_seen = false;
    const seeds: @import("root.zig").Seeds = .{};
    for (0..harness.determinism_seeds) |i| {
        const s = seeds.get(@intCast(i));
        const a = try harness.runOnce(PingPong.scenario, hosts, s, .swarm);
        if (PingPong.resends > 0) lost_seen = true;
        if (PingPong.stale > PingPong.resends) dup_seen = true;
        try testing.expectEqual(@as(u32, PingPong.requests), PingPong.replies);
        const b = try harness.runOnce(PingPong.scenario, hosts, s, .swarm);
        if (a != b) return error.NotDeterministic;
    }
    try testing.expect(lost_seen);
    try testing.expect(dup_seen);
}

test "datagrams: a partition drops them, healing lets them through" {
    const S = struct {
        var got: u32 = 0;
        var timeouts: u32 = 0;
        fn client(io: Io) !void {
            const s = try bindAny(io, 0);
            defer s.close(io);
            const to = srvAddr();
            var buf: [8]u8 = undefined;
            for (0..40) |_| {
                try io.sleep(.fromMilliseconds(50), .awake);
                try s.send(io, &to, "ping");
                if (s.receiveTimeout(io, &buf, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } })) |_| {
                    got += 1;
                } else |err| switch (err) {
                    error.Timeout => timeouts += 1,
                    else => return err,
                }
            }
        }
        fn scenario(w: *World) !void {
            got = 0;
            timeouts = 0;
            try w.spawn("srv", echoServer, .{w.io("srv")});
            try w.spawn("cli", client, .{w.io("cli")});
            try w.runFor(.fromMilliseconds(500));
            const before = got;
            if (before == 0) return error.NothingBeforePartition;
            try w.partition(&.{"srv"}, &.{"cli"});
            try w.runFor(.fromSeconds(1));
            if (timeouts < 5) return error.PartitionLetThrough;
            w.heal();
            try w.runFor(.fromSeconds(10));
            if (got + timeouts != 40 or got <= before) return error.NotHealed;
        }
    };
    try harness.expectDeterministic(S.scenario, hosts, harness.determinism_seeds, .must_vary);
}

test "datagrams: errors, unbound ports, a full queue, peek, crash" {
    const S = struct {
        var checked = false;
        fn main(io: Io) !void {
            const a = try bindAny(io, 5000);
            defer a.close(io);
            try testing.expectError(error.AddressInUse, bindAny(io, 5000));
            const foreign: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 2 }, .port = 1 } };
            try testing.expectError(error.AddressUnavailable, foreign.bind(io, .{ .mode = .dgram }));
            try testing.expectError(error.SocketModeUnsupported, srvAddr().bind(io, .{ .mode = .raw }));

            const self: net.IpAddress = .{ .ip4 = .loopback(5000) };
            var big: [net_max + 1]u8 = @splat(0);
            try testing.expectError(error.MessageOversize, a.send(io, &self, &big));
            const nowhere: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 192, 168, 1, 1 }, .port = 1 } };
            try testing.expectError(error.HostUnreachable, a.send(io, &nowhere, "x"));

            // Nobody on that port: the datagram vanishes, no error either side.
            const unbound: net.IpAddress = .{ .ip4 = .loopback(5001) };
            try a.send(io, &unbound, "lost");

            // Fill our own queue without reading: Linux's default receive buffer.
            var payload: [1000]u8 = @splat(7);
            for (0..300) |_| try a.send(io, &self, &payload);
            try io.sleep(.fromMilliseconds(10), .awake);
            var buf: [2000]u8 = undefined;
            var peeked: [1]net.IncomingMessage = .{.init};
            const pe, const pn = a.receiveManyTimeout(io, &peeked, &buf, .{ .peek = true }, .none);
            if (pe) |e| return e;
            try testing.expectEqual(1, pn);
            var n: usize = 0;
            while (true) : (n += 1) {
                const m = a.receiveTimeout(io, &buf, .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => break,
                    else => return err,
                };
                try testing.expectEqual(1000, m.data.len);
                try testing.expect(m.from.eql(&self));
            }
            try testing.expectEqual(208 * 1024 / 1000, n);

            // A short buffer truncates the datagram, which is consumed whole.
            try a.send(io, &self, "abcdef");
            const m = try a.receive(io, buf[0..3]);
            try testing.expectEqualStrings("abc", m.data);
            try testing.expect(m.flags.trunc);
            checked = true;
        }
        const net_max = 65507;

        fn listener(io: Io) !void {
            const s = try bindAny(io, port);
            defer s.close(io);
            var buf: [8]u8 = undefined;
            _ = try s.receive(io, &buf);
            return error.ShouldNotReceive;
        }
        fn scenario(w: *World) !void {
            checked = false;
            try w.spawn("srv", main, .{w.io("srv")});
            try w.runFor(.fromSeconds(1));
            if (!checked) return error.NotFinished;
            // A crash takes the host's sockets: the port is free after restart.
            try w.spawn("cli", listener, .{w.io("cli")});
            try w.runFor(.fromMilliseconds(10));
            try w.crash("cli");
            try w.restart("cli", listener, .{w.io("cli")});
            try w.runFor(.fromMilliseconds(10));
        }
    };
    try harness.expectDeterministic(S.scenario, hosts, harness.determinism_seeds, .may_be_constant);
}

test "fault_kinds keeps only the kinds asked for: duplicates without loss" {
    const only_dup: World.FaultKinds = .initOne(.net_duplicate);
    var dup_seen = false;
    const seeds: @import("root.zig").Seeds = .{};
    for (0..50) |i| {
        const s = seeds.get(@intCast(i));
        const full = try World.init(testing.allocator, .{ .seed = s, .hosts = hosts, .faults = .swarm });
        defer full.deinit();
        const w = try World.init(testing.allocator, .{ .seed = s, .hosts = hosts, .faults = .swarm, .fault_kinds = only_dup });
        defer w.deinit();
        const active = w.activeFaults();
        try testing.expect(active.subsetOf(only_dup));
        try testing.expectEqual(full.activeFaults().contains(.net_duplicate), active.contains(.net_duplicate));

        _ = try harness.runOnceWith(PingPong.scenario, .{ .seed = s, .hosts = hosts, .faults = .swarm, .fault_kinds = only_dup });
        try testing.expectEqual(@as(u32, 0), PingPong.resends);
        if (PingPong.stale > 0) dup_seen = true;
    }
    try testing.expect(dup_seen);
    try harness.expectDeterministicWith(PingPong.scenario, .{ .hosts = hosts, .faults = .swarm, .fault_kinds = only_dup }, harness.determinism_seeds, .must_vary);
}
