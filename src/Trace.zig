//! Every scheduling decision and observable event of a run, folded into one hash.
//! Two runs with the same seed must produce the same hash; the self-test checks that.
//! The last `ring_len` events are kept for failure reports.

const std = @import("std");
const Trace = @This();

pub const Mode = enum {
    /// Hash only.
    hash,
    /// Hash, plus the last `ring_len` events in memory for failure reports.
    ring,
};

pub const Kind = enum(u8) {
    spawn,
    run,
    block,
    wake,
    finish,
    timer,
    cancel,
    output,
    clock,
    // New kinds go last: the enum value is hashed, so reordering changes every hash.
    disk,
    crash,
    restart,
    fault,
    net,
    partition,
    heal,
    exit,
    unpartition,
    leak,
    log,
};

pub const Event = struct {
    step: u64,
    /// Virtual nanoseconds since the start of the world.
    time: u64,
    host: u16,
    task: u32,
    kind: Kind,
    /// Kind-specific detail. Never a pointer or anything address-derived.
    arg: u64,
};

pub const ring_len = 256;

mode: Mode,
hasher: std.hash.Wyhash,
count: u64 = 0,
ring: [ring_len]Event = undefined,
/// Sees every event as it is recorded (the full trace, for `--trace`). It must not touch
/// the simulation: it observes, it never feeds anything back.
sink: ?Sink = null,

pub const Sink = struct {
    context: *anyopaque,
    emit: *const fn (context: *anyopaque, e: Event) void,
};

pub fn init(mode: Mode, seed: u64) Trace {
    return .{ .mode = mode, .hasher = .init(seed) };
}

pub fn record(t: *Trace, e: Event) void {
    // Field by field in a fixed byte order: struct padding and endianness must not leak in.
    var buf: [8 + 8 + 2 + 4 + 1 + 8]u8 = undefined;
    std.mem.writeInt(u64, buf[0..8], e.step, .little);
    std.mem.writeInt(u64, buf[8..16], e.time, .little);
    std.mem.writeInt(u16, buf[16..18], e.host, .little);
    std.mem.writeInt(u32, buf[18..22], e.task, .little);
    buf[22] = @backingInt(e.kind);
    std.mem.writeInt(u64, buf[23..31], e.arg, .little);
    t.hasher.update(&buf);
    if (t.mode == .ring) t.ring[t.count % ring_len] = e;
    t.count += 1;
    if (t.sink) |k| k.emit(k.context, e);
}

pub fn hash(t: *const Trace) u64 {
    var h = t.hasher;
    return h.final();
}

/// The recorded tail, oldest first. Empty in `.hash` mode.
pub fn tail(t: *const Trace, out: *[ring_len]Event) []const Event {
    if (t.mode != .ring) return out[0..0];
    const n: usize = @intCast(@min(t.count, ring_len));
    const start = t.count - n;
    for (0..n) |i| out[i] = t.ring[@intCast((start + i) % ring_len)];
    return out[0..n];
}

test "hash depends on every field and on order" {
    const e: Event = .{ .step = 1, .time = 2, .host = 3, .task = 4, .kind = .run, .arg = 5 };
    var a: Trace = .init(.hash, 0);
    a.record(e);
    var b: Trace = .init(.hash, 0);
    b.record(e);
    try std.testing.expectEqual(a.hash(), b.hash());

    var c: Trace = .init(.hash, 0);
    var e2 = e;
    e2.arg = 6;
    c.record(e2);
    try std.testing.expect(a.hash() != c.hash());

    var x: Trace = .init(.hash, 0);
    x.record(e);
    x.record(e2);
    var y: Trace = .init(.hash, 0);
    y.record(e2);
    y.record(e);
    try std.testing.expect(x.hash() != y.hash());
}

test "ring keeps the last events in order" {
    var t: Trace = .init(.ring, 0);
    for (0..ring_len + 10) |i| t.record(.{ .step = i, .time = 0, .host = 0, .task = 0, .kind = .run, .arg = 0 });
    var buf: [ring_len]Event = undefined;
    const events = t.tail(&buf);
    try std.testing.expectEqual(@as(usize, ring_len), events.len);
    try std.testing.expectEqual(@as(u64, 10), events[0].step);
    try std.testing.expectEqual(@as(u64, ring_len + 9), events[ring_len - 1].step);
}
