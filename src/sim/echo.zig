//! Workload `echo` (M3 demo): two clients stream numbered records to a server, which
//! hands them in order to a downstream sink and acknowledges each one by echoing its
//! number. The network is not kind: a client is cut off from the server for a while, and
//! the server crashes and restarts. Clients reconnect and carry on; the check is that the
//! sink gets every record of every client exactly once, in order, and that every client
//! finishes once the network heals.
//!
//! Done right, a client resends everything after the last acknowledged record when it
//! reconnects. `--buggy` resends only what it had not written yet: it takes a successful
//! `write` as proof of delivery. That holds on a quiet network and in every test without
//! faults, but a write only reaches the socket's send buffer; a partition or a crash loses
//! what was in flight. The server then sees a gap, or, when a full window of records was
//! lost, the client waits forever for acknowledgements the server cannot send.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const norn = @import("norn");

pub const hosts: []const []const u8 = &.{ "srv", "c1", "c2" };

/// Reconnects resume after the last record written, not the last one acknowledged.
pub var buggy = false;

const port = 9000;
const clients = 2;
const records = 100;
/// Records a client may have written but not yet seen acknowledged.
const in_flight = 4;

const State = struct {
    /// The sink: what the downstream consumer has, per client. It is outside the server,
    /// so a server crash does not lose it.
    delivered: [clients]u32 = @splat(0),
    /// Per client: how many records it saw acknowledged.
    acked: [clients]u32 = @splat(0),
    finished: u32 = 0,
    reconnects: u32 = 0,
    violation: ?Violation = null,
    partition_at_ms: u64 = 0,
    partition_ms: u64 = 0,
    crash_at_ms: u64 = 0,
    down_ms: u64 = 0,
};

const Violation = struct { err: anyerror, client: u32, got: u32, want: u32 };

var state: State = .{};

// --- server ----------------------------------------------------------------------------

fn server(io: Io) !void {
    const addr: net.IpAddress = .{ .ip4 = .unspecified(port) };
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    while (true) {
        const s = try srv.accept(io);
        _ = try io.concurrent(serve, .{ io, s });
    }
}

/// One connection: lines "<client> <seq>", answered with "<seq>", the number of the last
/// record the sink has from that client. A connection that breaks just ends; the client
/// will come back.
fn serve(io: Io, s: net.Stream) void {
    defer s.close(io);
    var rbuf: [64]u8 = undefined;
    var wbuf: [64]u8 = undefined;
    var r = s.reader(io, &rbuf);
    var w = s.writer(io, &wbuf);
    while (true) {
        const line = r.interface.takeDelimiterExclusive('\n') catch return;
        r.interface.toss(1);
        const c, const seq = parseRecord(line) orelse return violate(error.GarbledRecord, 0, 0, 0);
        const want = state.delivered[c];
        if (seq > want) return violate(error.GapInStream, c, seq, want);
        if (seq == want) state.delivered[c] += 1; // else a resend of a delivered record
        w.interface.print("{d}\n", .{state.delivered[c] - 1}) catch return;
        w.interface.flush() catch return;
    }
}

fn violate(err: anyerror, c: u32, got: u32, want: u32) void {
    if (state.violation == null) state.violation = .{ .err = err, .client = c, .got = got, .want = want };
}

fn parseRecord(line: []const u8) ?struct { u32, u32 } {
    const sp = std.mem.findScalar(u8, line, ' ') orelse return null;
    const c = std.fmt.parseInt(u32, line[0..sp], 10) catch return null;
    const seq = std.fmt.parseInt(u32, line[sp + 1 ..], 10) catch return null;
    if (c >= clients or seq >= records) return null;
    return .{ c, seq };
}

// --- client ----------------------------------------------------------------------------

fn client(io: Io, id: u32) !void {
    defer state.finished += 1;
    var next: u32 = 0; // next record to write
    var backoff: u64 = 50;
    while (state.acked[id] < records) {
        const s = connect(io) catch {
            try io.sleep(.fromMilliseconds(@intCast(backoff)), .awake);
            backoff = @min(backoff * 2, 2000);
            continue;
        };
        defer s.close(io);
        backoff = 50;
        if (!buggy) next = state.acked[id];
        session(io, s, id, &next) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => state.reconnects += 1,
        };
    }
}

fn connect(io: Io) !net.Stream {
    const name = try net.HostName.init("srv");
    return name.connect(io, port, .{ .mode = .stream, .timeout = .{ .duration = .{
        .raw = .fromSeconds(5),
        .clock = .awake,
    } } });
}

fn session(io: Io, s: net.Stream, id: u32, next: *u32) !void {
    var wbuf: [64]u8 = undefined;
    var w = s.writer(io, &wbuf);
    var acks: Lines = .{};
    const acked = &state.acked[id];
    while (acked.* < records) {
        while (next.* < records and next.* - acked.* < in_flight) : (next.* += 1) {
            try w.interface.print("{d} {d}\n", .{ id, next.* });
            try w.interface.flush();
            var pause: [1]u8 = undefined;
            io.random(&pause);
            try io.sleep(.fromMilliseconds(pause[0] % 80), .awake);
        }
        const line = try acks.next(io, s);
        const seq = std.fmt.parseInt(u32, line, 10) catch return error.GarbledAck;
        if (seq + 1 > acked.*) acked.* = seq + 1;
    }
}

/// Reads acknowledgements, giving up on a silent connection. The timeout is needed: if
/// the server crashes after receiving every record the client wrote but before
/// acknowledging them, the client has nothing left to send, so nothing would ever tell
/// it that the connection is gone (TCP without keepalive). norn found this.
const Lines = struct {
    buf: [64]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    const ack_timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } };

    fn next(l: *Lines, io: Io, s: net.Stream) ![]const u8 {
        while (true) {
            if (std.mem.findScalar(u8, l.buf[l.start..l.end], '\n')) |i| {
                const line = l.buf[l.start..][0..i];
                l.start += i + 1;
                return line;
            }
            if (l.start > 0) {
                std.mem.copyForwards(u8, &l.buf, l.buf[l.start..l.end]);
                l.end -= l.start;
                l.start = 0;
            }
            if (l.end == l.buf.len) return error.LineTooLong;
            var vec = [_][]u8{l.buf[l.end..]};
            const r = try io.operateTimeout(.{ .net_read = .{ .socket_handle = s.socket.handle, .data = &vec } }, ack_timeout);
            const n = (try r.net_read).data_len;
            if (n == 0) return error.EndOfStream;
            l.end += n;
        }
    }
};

// --- scenario --------------------------------------------------------------------------

pub fn scenario(w: *norn.World) !void {
    state = .{};
    // Fault plan, all from the seed: c1 cut off from srv for 1..25s, starting while
    // records flow; srv crashes once and stays down 0.1..3s.
    var prng: std.Random.DefaultPrng = .init(w.seed());
    const r = prng.random();
    state.partition_at_ms = r.intRangeLessThan(u64, 200, 2200);
    state.partition_ms = r.intRangeLessThan(u64, 1000, 25_000);
    state.crash_at_ms = r.intRangeLessThan(u64, 200, 3200);
    state.down_ms = r.intRangeLessThan(u64, 100, 3000);

    try w.spawn("srv", server, .{w.io("srv")});
    try w.spawn("c1", client, .{ w.io("c1"), 0 });
    try w.spawn("c2", client, .{ w.io("c2"), 1 });

    const Ev = enum { cut, crash, restart, heal };
    var plan = [_]struct { u64, Ev }{
        .{ state.partition_at_ms, .cut },
        .{ state.crash_at_ms, .crash },
        .{ state.crash_at_ms + state.down_ms, .restart },
        .{ state.partition_at_ms + state.partition_ms, .heal },
    };
    std.mem.sort(@TypeOf(plan[0]), &plan, {}, struct {
        fn lt(_: void, a: @TypeOf(plan[0]), b: @TypeOf(plan[0])) bool {
            return a[0] < b[0] or (a[0] == b[0] and @backingInt(a[1]) < @backingInt(b[1]));
        }
    }.lt);
    var t: u64 = 0;
    for (plan) |step| {
        try w.runFor(.fromMilliseconds(@intCast(step[0] - t)));
        t = step[0];
        if (state.violation) |v| return v.err;
        switch (step[1]) {
            .cut => try w.partition(&.{"c1"}, &.{"srv"}),
            .crash => try w.crash("srv"),
            .restart => try w.restart("srv", server, .{w.io("srv")}),
            .heal => w.heal(),
        }
    }
    w.runUntil(settled, .fromSeconds(120)) catch |err| switch (err) {
        // A client waiting for an acknowledgement that cannot come.
        error.Timeout, error.Deadlock => return error.ClientsStuck,
        else => |e| return e,
    };
    if (state.violation) |v| return v.err;
    for (state.delivered, state.acked) |d, a| {
        if (a != records) return error.ClientsStuck;
        if (d != records) return error.RecordLost;
    }
}

fn settled() bool {
    return state.violation != null or state.finished == clients;
}

pub fn summary(out: *Io.Writer) Io.Writer.Error!void {
    var delivered: u32 = 0;
    for (state.delivered) |d| delivered += d;
    try out.print("{d}/{d} records delivered, {d} reconnects; c1 cut off at {d}ms for {d}ms, srv down at {d}ms for {d}ms", .{
        delivered,             clients * records,  state.reconnects,
        state.partition_at_ms, state.partition_ms, state.crash_at_ms,
        state.down_ms,
    });
    if (state.violation) |v| try out.print(", error.{t}: client {d} sent record {d}, sink expected {d}", .{ v.err, v.client, v.got, v.want });
}
