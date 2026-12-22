//! The network: TCP-like streams between hosts. No scheduling here; the `std.Io` ops in
//! `World.zig` call into it and wait on a per-host futex word when an op would block.
//!
//! The model, per connection direction:
//! - Bytes written become segments, delivered in order after a one-way latency. Unread
//!   plus in-flight bytes are capped by `window`; a writer beyond it blocks (backpressure).
//! - While the link is partitioned, or the receiving host is down, segments are held and
//!   retransmitted with exponential backoff. After `give_up_ns` the sender's side of the
//!   connection fails with `ConnectionTimedOut`. The receiver is not told, as in TCP.
//! - A host that crashed loses its connections silently (no FIN, no RST). Once it is back,
//!   anything arriving for a connection it lost is answered with a reset.
//! - Closing with unread data resets the connection, as Linux does; otherwise the peer
//!   reads end-of-stream after the data already sent.
//!
//! Datagrams (UDP) take one latency each, drawn on its own, so they can arrive out of
//! order even without faults. One that finds the link cut or the host down when it
//! arrives, no socket bound to its port, or a full receive queue, is dropped silently.
//!
//! With `.swarm`, each seed also draws: random resets, short writes, segments split in
//! pieces (short reads), latency spikes, "weather" (a host cut off from the others for a
//! while, at random times), and lost and duplicated datagrams. `heal` stops all of it.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Prng = @import("Prng.zig");

const Net = @This();

const ns_per_us = std.time.ns_per_us;
const ns_per_ms = std.time.ns_per_ms;
const ns_per_s = std.time.ns_per_s;

/// Unread plus in-flight bytes allowed per direction.
pub const window = 64 * 1024;
/// How long a sender retransmits into a partition before giving up.
pub const give_up_ns: u64 = 15 * ns_per_s;
const min_rto: u64 = 200 * ns_per_ms;
const max_rto: u64 = 3 * ns_per_s;
pub const first_ephemeral_port = 49152;

gpa: Allocator,
prng: Prng,
faults: Faults,
/// One-way latency between two different hosts, drawn per world.
link_base: u64,
hosts: []HostState,
conns: std.ArrayList(*Conn) = .empty,
listeners: std.ArrayList(*Listener) = .empty,
dgram_sockets: std.ArrayList(*DgramSocket) = .empty,
next_dgram_id: u32 = 1,
events: EventQueue = .empty,
event_seq: u64 = 0,
cuts: std.ArrayList(Cut) = .empty,
next_conn_id: u32 = 1,

const HostState = struct {
    up: bool = true,
    next_port: u16 = first_ephemeral_port,
    /// Something changed for this host's sockets; World wakes its waiters.
    dirty: bool = false,
};

/// Chances per 10_000 writes. All zero unless `.swarm`.
pub const Faults = struct {
    reset: u32 = 0,
    short_write: u32 = 0,
    split: u32 = 0,
    spike: u32 = 0,
    weather: bool = false,
    /// Datagrams lost, and delivered twice.
    drop: u32 = 0,
    duplicate: u32 = 0,

    pub const Kind = enum(u8) { reset, short_write, split, spike, drop, duplicate };

    pub fn draw(p: *Prng) Faults {
        var f: Faults = .{};
        if (p.chance(1, 2)) f.reset = @intCast(1 + p.below(30));
        if (p.chance(1, 2)) f.short_write = @intCast(1 + p.below(3000));
        if (p.chance(1, 2)) f.split = @intCast(1 + p.below(3000));
        if (p.chance(1, 2)) f.spike = @intCast(1 + p.below(500));
        f.weather = p.chance(1, 2);
        // Drawn last, so the stream faults of a seed are what they were before datagrams.
        if (p.chance(1, 2)) f.drop = @intCast(1 + p.below(2000));
        if (p.chance(1, 2)) f.duplicate = @intCast(1 + p.below(500));
        return f;
    }
};

pub const Broken = enum { reset, timed_out };

pub const Endpoint = struct {
    conn: *Conn,
    side: u1,
    host: u16,
    local: net.Ip4Address,
    remote: net.Ip4Address,
    /// Delivered, not yet read.
    recv: std.ArrayList(u8) = .empty,
    fin_received: bool = false,
    broken: ?Broken = null,
    shut_read: bool = false,
    shut_write: bool = false,
    /// The program closed its handle.
    closed: bool = false,
    /// Its host crashed.
    dead: bool = false,

    pub fn peer(e: *Endpoint) *Endpoint {
        return &e.conn.ends[1 - e.side];
    }

    fn out(e: *Endpoint) *Direction {
        return &e.conn.dirs[e.side];
    }
};

const Segment = struct {
    at: u64,
    kind: enum { data, fin, rst },
    bytes: []u8 = &.{},
};

/// Segments from `ends[i]` to `ends[1 - i]`, in order.
const Direction = struct {
    queue: std.ArrayList(Segment) = .empty,
    in_flight: usize = 0,
    held_since: ?u64 = null,
    rto: u64 = min_rto,
    scheduled: bool = false,
};

pub const Conn = struct {
    id: u32,
    ends: [2]Endpoint,
    dirs: [2]Direction = .{ .{}, .{} },
};

pub const Listener = struct {
    host: u16,
    address: net.Ip4Address,
    backlog: std.ArrayList(*Endpoint) = .empty,
    limit: usize,
    closed: bool = false,
};

/// A bound datagram socket.
pub const DgramSocket = struct {
    id: u32,
    host: u16,
    address: net.Ip4Address,
    queue: std.ArrayList(Datagram) = .empty,
    queued_bytes: usize = 0,
};

pub const Datagram = struct { from: net.Ip4Address, bytes: []u8 };

/// The largest UDP payload over IPv4.
pub const max_datagram = 65507;
/// Bytes a socket queues before it drops arrivals: Linux's default receive buffer.
pub const dgram_queue_bytes = 208 * 1024;

const Cut = struct {
    a: u16,
    b: u16,
    weather: bool,

    fn joins(c: Cut, a: u16, b: u16) bool {
        return (c.a == a and c.b == b) or (c.a == b and c.b == a);
    }
};

const Event = struct {
    time: u64,
    seq: u64,
    what: union(enum) {
        deliver: struct { conn: *Conn, dir: u1 },
        datagram: struct { to: net.Ip4Address, host: u16, from: net.Ip4Address, src: u16, bytes: []u8, lost: bool },
        weather,
    },

    fn order(_: void, a: Event, b: Event) std.math.Order {
        return switch (std.math.order(a.time, b.time)) {
            .eq => std.math.order(a.seq, b.seq),
            else => |o| o,
        };
    }
};
const EventQueue = std.PriorityQueue(Event, void, Event.order);

pub fn init(gpa: Allocator, host_count: usize, seed: u64, faults: Faults) Allocator.Error!Net {
    var prng: Prng = .init(seed);
    const link_base = 50 * ns_per_us + prng.below(450 * ns_per_us);
    const hosts = try gpa.alloc(HostState, host_count);
    @memset(hosts, .{});
    var n: Net = .{ .gpa = gpa, .prng = prng, .faults = faults, .link_base = link_base, .hosts = hosts };
    if (faults.weather and host_count > 1) n.schedule(n.prng.below(ns_per_s), .weather);
    return n;
}

pub fn deinit(n: *Net) void {
    const gpa = n.gpa;
    for (n.conns.items) |c| {
        for (&c.ends) |*e| e.recv.deinit(gpa);
        for (&c.dirs) |*d| {
            for (d.queue.items) |s| gpa.free(s.bytes);
            d.queue.deinit(gpa);
        }
        gpa.destroy(c);
    }
    n.conns.deinit(gpa);
    for (n.listeners.items) |l| {
        l.backlog.deinit(gpa);
        gpa.destroy(l);
    }
    n.listeners.deinit(gpa);
    for (n.dgram_sockets.items) |d| n.freeDgram(d);
    n.dgram_sockets.deinit(gpa);
    for (n.events.items) |e| if (e.what == .datagram) gpa.free(e.what.datagram.bytes);
    n.events.deinit(gpa);
    n.cuts.deinit(gpa);
    gpa.free(n.hosts);
}

// ---------------------------------------------------------------------------------------
// Addresses
// ---------------------------------------------------------------------------------------

/// Host `i` is 10.0.x.y with x.y = i + 1.
pub fn hostIp(i: u16) [4]u8 {
    const v: u16 = i + 1;
    return .{ 10, 0, @intCast(v >> 8), @truncate(v) };
}

/// The host an address names, seen from host `from`. Loopback and 0.0.0.0 are `from`.
pub fn hostOfIp(n: *const Net, bytes: [4]u8, from: u16) ?u16 {
    if (bytes[0] == 127 or std.mem.eql(u8, &bytes, &.{ 0, 0, 0, 0 })) return from;
    if (bytes[0] != 10 or bytes[1] != 0) return null;
    const v = @as(u16, bytes[2]) << 8 | bytes[3];
    if (v == 0 or v > n.hosts.len) return null;
    return v - 1;
}

pub fn reachable(n: *const Net, a: u16, b: u16) bool {
    if (a == b) return true;
    for (n.cuts.items) |c| if (c.joins(a, b)) return false;
    return true;
}

/// Reachable and the other end is up: a packet sent now from `a` gets to `b`.
pub fn routable(n: *const Net, a: u16, b: u16) bool {
    return n.hosts[b].up and n.reachable(a, b);
}

/// One-way latency for one packet.
pub fn latency(n: *Net, a: u16, b: u16) u64 {
    if (a == b) return 2 * ns_per_us + n.prng.below(8 * ns_per_us);
    var d = n.link_base + n.prng.below(n.link_base / 2 + 1);
    if (n.fault(.spike)) d += ns_per_ms + n.prng.below(50 * ns_per_ms);
    return d;
}

fn fault(n: *Net, comptime kind: Faults.Kind) bool {
    const rate = @field(n.faults, @tagName(kind));
    return rate != 0 and n.prng.chance(rate, 10_000);
}

// ---------------------------------------------------------------------------------------
// Partitions, crashes
// ---------------------------------------------------------------------------------------

/// A scenario cut, kept apart from swarm weather: a link that weather has already cut still
/// gets its own entry, or the partition would end with the weather.
pub fn cut(n: *Net, a: u16, b: u16) void {
    if (a == b) return;
    for (n.cuts.items) |c| if (!c.weather and c.joins(a, b)) return;
    n.cuts.append(n.gpa, .{ .a = a, .b = b, .weather = false }) catch oom();
}

/// Removes the scenario's cuts between `a` and `b` (either order). Swarm weather cuts
/// stay: they end on their own schedule.
pub fn uncut(n: *Net, a: u16, b: u16) void {
    var i: usize = 0;
    while (i < n.cuts.items.len) {
        const c = n.cuts.items[i];
        if (!c.weather and c.joins(a, b)) {
            _ = n.cuts.orderedRemove(i);
        } else i += 1;
    }
}

/// Removes every partition and turns off every network fault, for good.
pub fn heal(n: *Net) void {
    n.cuts.clearRetainingCapacity();
    n.faults = .{};
}

/// Power loss: the host's sockets vanish without telling anyone.
pub fn crashHost(n: *Net, h: u16) void {
    n.hosts[h].up = false;
    for (n.conns.items) |c| for (&c.ends) |*e| if (e.host == h and !e.dead) {
        e.dead = true;
        e.closed = true;
        e.recv.clearAndFree(n.gpa);
    };
    var i: usize = 0;
    while (i < n.listeners.items.len) {
        const l = n.listeners.items[i];
        if (l.host == h) {
            l.backlog.deinit(n.gpa);
            n.gpa.destroy(l);
            _ = n.listeners.orderedRemove(i);
        } else i += 1;
    }
    i = 0;
    while (i < n.dgram_sockets.items.len) {
        const d = n.dgram_sockets.items[i];
        if (d.host == h) {
            n.freeDgram(d);
            _ = n.dgram_sockets.orderedRemove(i);
        } else i += 1;
    }
}

pub fn restartHost(n: *Net, h: u16) void {
    n.hosts[h].up = true;
}

// ---------------------------------------------------------------------------------------
// Listen, connect, accept
// ---------------------------------------------------------------------------------------

pub const ListenError = error{ AddressInUse, AddressUnavailable };

pub fn listen(n: *Net, h: u16, address: net.Ip4Address, backlog: u31) ListenError!*Listener {
    const ip = address.bytes;
    const ok = ip[0] == 127 or std.mem.eql(u8, &ip, &.{ 0, 0, 0, 0 }) or std.mem.eql(u8, &ip, &hostIp(h));
    if (!ok) return error.AddressUnavailable;
    var port = address.port;
    if (port == 0) port = n.ephemeralPort(h);
    for (n.listeners.items) |l| if (l.host == h and l.address.port == port) return error.AddressInUse;
    const l = n.gpa.create(Listener) catch oom();
    l.* = .{ .host = h, .address = .{ .bytes = ip, .port = port }, .limit = @max(backlog, 1) };
    n.listeners.append(n.gpa, l) catch oom();
    return l;
}

pub fn closeListener(n: *Net, l: *Listener, now: u64) void {
    // Connections never accepted are reset.
    for (l.backlog.items) |e| {
        e.closed = true;
        n.send(e, now, .rst, &.{});
    }
    for (n.listeners.items, 0..) |x, i| if (x == l) {
        _ = n.listeners.orderedRemove(i);
        break;
    };
    l.backlog.deinit(n.gpa);
    n.gpa.destroy(l);
}

pub fn accept(n: *Net, l: *Listener) ?*Endpoint {
    _ = n;
    if (l.backlog.items.len == 0) return null;
    return l.backlog.orderedRemove(0);
}

pub const SynResult = union(enum) {
    refused,
    /// Backlog full: the SYN is dropped and the client retries.
    dropped,
    accepted: *Endpoint,
};

/// A SYN from `client` arrives at `server`. On success the connection exists and its
/// server end waits in the listener's backlog. Returns the client end.
pub fn syn(n: *Net, client: u16, server: u16, port: u16) SynResult {
    const l = for (n.listeners.items) |l| {
        if (l.host == server and l.address.port == port) break l;
    } else return .refused;
    if (l.backlog.items.len >= l.limit) return .dropped;
    const c = n.newConn(client, server, port);
    l.backlog.append(n.gpa, &c.ends[1]) catch oom();
    n.hosts[server].dirty = true;
    return .{ .accepted = &c.ends[0] };
}

/// Two connected endpoints on one host, as `socketpair` gives.
pub fn pair(n: *Net, h: u16) [2]*Endpoint {
    const c = n.newConn(h, h, n.ephemeralPort(h));
    return .{ &c.ends[0], &c.ends[1] };
}

fn newConn(n: *Net, client: u16, server: u16, port: u16) *Conn {
    const c = n.gpa.create(Conn) catch oom();
    const client_addr: net.Ip4Address = .{ .bytes = hostIp(client), .port = n.ephemeralPort(client) };
    const server_addr: net.Ip4Address = .{ .bytes = hostIp(server), .port = port };
    c.* = .{
        .id = n.next_conn_id,
        .ends = .{
            .{ .conn = c, .side = 0, .host = client, .local = client_addr, .remote = server_addr },
            .{ .conn = c, .side = 1, .host = server, .local = server_addr, .remote = client_addr },
        },
    };
    n.next_conn_id += 1;
    n.conns.append(n.gpa, c) catch oom();
    return c;
}

fn ephemeralPort(n: *Net, h: u16) u16 {
    const s = &n.hosts[h];
    const p = s.next_port;
    s.next_port = if (p == std.math.maxInt(u16)) first_ephemeral_port else p + 1;
    return p;
}

// ---------------------------------------------------------------------------------------
// Streams
// ---------------------------------------------------------------------------------------

pub const ReadError = error{ ConnectionResetByPeer, ConnectionTimedOut };
pub const WriteError = error{ ConnectionResetByPeer, ConnectionTimedOut, SocketUnconnected };

fn brokenError(b: Broken) ReadError {
    return switch (b) {
        .reset => error.ConnectionResetByPeer,
        .timed_out => error.ConnectionTimedOut,
    };
}

/// Returns null if the read would block. 0 is end-of-stream.
pub fn read(n: *Net, e: *Endpoint, data: []const []u8) ReadError!?usize {
    if (e.broken) |b| return brokenError(b);
    if (e.shut_read) return 0;
    const avail = e.recv.items.len;
    if (avail == 0) return if (e.fin_received) 0 else null;
    var done: usize = 0;
    for (data) |d| {
        const k = @min(d.len, avail - done);
        @memcpy(d[0..k], e.recv.items[done..][0..k]);
        done += k;
        if (done == avail) break;
    }
    const rest = avail - done;
    std.mem.copyForwards(u8, e.recv.items[0..rest], e.recv.items[done..]);
    e.recv.shrinkRetainingCapacity(rest);
    // The window opened: a blocked writer on the other side may continue.
    n.hosts[e.peer().host].dirty = true;
    return done;
}

/// Writes `header`, then `data` with its last slice repeated `splat` times. Returns null
/// if the window is full.
pub fn write(n: *Net, e: *Endpoint, now: u64, header: []const u8, data: []const []const u8, splat: usize) WriteError!?usize {
    if (e.broken) |b| return brokenError(b);
    if (e.shut_write or e.closed) return error.SocketUnconnected;
    const p = e.peer();
    const d = e.out();
    const avail = window -| (d.in_flight + p.recv.items.len);
    if (avail == 0) return null;
    var total = header.len;
    if (data.len > 0) {
        for (data[0 .. data.len - 1]) |x| total += x.len;
        total += data[data.len - 1].len * splat;
    }
    if (total == 0) return 0;
    if (n.fault(.reset)) {
        n.breakConn(e.conn, .reset);
        return error.ConnectionResetByPeer;
    }
    var len = @min(total, avail);
    if (len > 1 and n.fault(.short_write)) len = 1 + n.prng.below(len - 1);

    const buf = n.gpa.alloc(u8, len) catch oom();
    defer n.gpa.free(buf);
    var off: usize = 0;
    const Put = struct {
        fn f(dst: []u8, o: *usize, src: []const u8) void {
            const k = @min(src.len, dst.len - o.*);
            @memcpy(dst[o.*..][0..k], src[0..k]);
            o.* += k;
        }
    };
    Put.f(buf, &off, header);
    if (data.len > 0) {
        for (data[0 .. data.len - 1]) |x| Put.f(buf, &off, x);
        var i: usize = 0;
        while (i < splat and off < len) : (i += 1) Put.f(buf, &off, data[data.len - 1]);
    }
    assert(off == len);

    var start: usize = 0;
    while (start < len) {
        var piece = len - start;
        if (piece > 1 and n.fault(.split)) piece = 1 + n.prng.below(piece - 1);
        n.send(e, now, .data, buf[start..][0..piece]);
        start += piece;
    }
    d.in_flight += len;
    return len;
}

pub const ShutdownError = error{ConnectionResetByPeer};

pub fn shutdown(n: *Net, e: *Endpoint, now: u64, how: net.ShutdownHow) ShutdownError!void {
    if (e.broken != null) return error.ConnectionResetByPeer;
    if (how != .recv and !e.shut_write) {
        e.shut_write = true;
        n.send(e, now, .fin, &.{});
    }
    if (how != .send) {
        e.shut_read = true;
        e.recv.clearAndFree(n.gpa);
    }
}

/// The program closed its handle.
pub fn close(n: *Net, e: *Endpoint, now: u64) void {
    if (e.closed) return;
    e.closed = true;
    if (e.broken == null and !e.dead) {
        if (e.recv.items.len > 0) {
            n.send(e, now, .rst, &.{});
        } else if (!e.shut_write) {
            e.shut_write = true;
            n.send(e, now, .fin, &.{});
        }
    }
    e.recv.clearAndFree(n.gpa);
}

fn send(n: *Net, e: *Endpoint, now: u64, kind: @FieldType(Segment, "kind"), bytes: []const u8) void {
    const d = e.out();
    var at = now + n.latency(e.host, e.peer().host);
    if (d.queue.getLastOrNull()) |last| at = @max(at, last.at);
    d.queue.append(n.gpa, .{ .at = at, .kind = kind, .bytes = n.gpa.dupe(u8, bytes) catch oom() }) catch oom();
    if (!d.scheduled) {
        d.scheduled = true;
        n.schedule(at, .{ .deliver = .{ .conn = e.conn, .dir = e.side } });
    }
}

/// Both ends see the connection fail.
fn breakConn(n: *Net, c: *Conn, b: Broken) void {
    for (&c.ends) |*e| if (!e.dead) {
        if (e.broken == null) e.broken = b;
        e.recv.clearAndFree(n.gpa);
        n.hosts[e.host].dirty = true;
    };
    for (&c.dirs) |*d| n.dropQueue(d);
}

fn dropQueue(n: *Net, d: *Direction) void {
    for (d.queue.items) |s| n.gpa.free(s.bytes);
    d.queue.clearRetainingCapacity();
    d.in_flight = 0;
}

// ---------------------------------------------------------------------------------------
// Datagrams
// ---------------------------------------------------------------------------------------

pub fn bind(n: *Net, h: u16, address: net.Ip4Address) ListenError!*DgramSocket {
    const ip = address.bytes;
    const ok = ip[0] == 127 or std.mem.eql(u8, &ip, &.{ 0, 0, 0, 0 }) or std.mem.eql(u8, &ip, &hostIp(h));
    if (!ok) return error.AddressUnavailable;
    var port = address.port;
    if (port == 0) port = n.ephemeralPort(h);
    for (n.dgram_sockets.items) |d| if (d.host == h and d.address.port == port) return error.AddressInUse;
    const d = n.gpa.create(DgramSocket) catch oom();
    d.* = .{ .id = n.next_dgram_id, .host = h, .address = .{ .bytes = ip, .port = port } };
    n.next_dgram_id += 1;
    n.dgram_sockets.append(n.gpa, d) catch oom();
    return d;
}

pub fn closeDgram(n: *Net, d: *DgramSocket) void {
    for (n.dgram_sockets.items, 0..) |x, i| if (x == d) {
        _ = n.dgram_sockets.orderedRemove(i);
        break;
    };
    n.freeDgram(d);
}

fn freeDgram(n: *Net, d: *DgramSocket) void {
    for (d.queue.items) |g| n.gpa.free(g.bytes);
    d.queue.deinit(n.gpa);
    n.gpa.destroy(d);
}

pub const SendToError = error{ MessageOversize, HostUnreachable };

/// Puts a datagram on the wire. It never blocks; whether it arrives is decided later.
pub fn sendTo(n: *Net, d: *DgramSocket, now: u64, to: net.Ip4Address, data: []const u8) SendToError!void {
    if (data.len > max_datagram) return error.MessageOversize;
    const dst = n.hostOfIp(to.bytes, d.host) orelse return error.HostUnreachable;
    // Receivers see the host's own address, not the wildcard it may have bound.
    const from: net.Ip4Address = .{ .bytes = if (dst == d.host) to.bytes else hostIp(d.host), .port = d.address.port };
    const copies: usize = if (n.fault(.duplicate)) 2 else 1;
    for (0..copies) |_| {
        const lost = n.fault(.drop);
        const bytes = n.gpa.dupe(u8, data) catch oom();
        n.schedule(now + n.latency(d.host, dst), .{ .datagram = .{
            .to = to,
            .host = dst,
            .from = from,
            .src = d.host,
            .bytes = bytes,
            .lost = lost,
        } });
    }
}

/// Takes the oldest queued datagram, or null if none. With `peek` it stays queued and
/// the bytes stay owned by the socket; otherwise the caller frees them.
pub fn receiveFrom(n: *Net, d: *DgramSocket, peek: bool) ?Datagram {
    if (d.queue.items.len == 0) return null;
    if (peek) return d.queue.items[0];
    const g = d.queue.orderedRemove(0);
    d.queued_bytes -= g.bytes.len;
    _ = n;
    return g;
}

fn arrive(n: *Net, x: @FieldType(@FieldType(Event, "what"), "datagram"), fired: *std.ArrayList(Fired)) void {
    const sock = for (n.dgram_sockets.items) |d| {
        if (d.host == x.host and d.address.port == x.to.port) break d;
    } else null;
    const ok = !x.lost and n.routable(x.src, x.host) and sock != null and
        sock.?.queued_bytes + x.bytes.len <= dgram_queue_bytes;
    if (!ok) {
        n.gpa.free(x.bytes);
        fired.append(n.gpa, .{ .kind = .datagram_dropped, .conn = x.to.port, .host = x.host, .bytes = x.bytes.len }) catch oom();
        return;
    }
    const d = sock.?;
    d.queue.append(n.gpa, .{ .from = x.from, .bytes = x.bytes }) catch oom();
    d.queued_bytes += x.bytes.len;
    n.hosts[x.host].dirty = true;
    fired.append(n.gpa, .{ .kind = .datagram, .conn = d.id, .host = x.host, .bytes = x.bytes.len }) catch oom();
}

// ---------------------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------------------

fn schedule(n: *Net, time: u64, what: @FieldType(Event, "what")) void {
    n.events.push(n.gpa, .{ .time = time, .seq = n.event_seq, .what = what }) catch oom();
    n.event_seq += 1;
}

/// The next event time. Weather alone does not keep a world from being quiescent, so
/// callers checking for deadlock pass `include_weather = false`.
pub fn nextTime(n: *const Net, include_weather: bool) ?u64 {
    if (include_weather) return if (n.events.peek()) |e| e.time else null;
    var best: ?u64 = null;
    for (n.events.items) |e| if (e.what != .weather) {
        best = if (best) |b| @min(b, e.time) else e.time;
    };
    return best;
}

/// Delivery events with a time <= `now` that fired, for the trace.
/// `conn` is the connection id, the datagram socket id, or for a dropped datagram the port.
pub const Fired = struct { kind: enum { stream, datagram, datagram_dropped } = .stream, conn: u32, host: u16, bytes: usize };

/// Runs every event due at `now`. Reports deliveries through `fired`.
pub fn fire(n: *Net, now: u64, fired: *std.ArrayList(Fired)) void {
    while (n.events.peek()) |ev| {
        if (ev.time > now) break;
        _ = n.events.pop();
        switch (ev.what) {
            .deliver => |x| n.deliver(x.conn, x.dir, now, fired),
            .datagram => |x| n.arrive(x, fired),
            .weather => n.weather(now),
        }
    }
}

fn deliver(n: *Net, c: *Conn, dir: u1, now: u64, fired: *std.ArrayList(Fired)) void {
    const d = &c.dirs[dir];
    const src = &c.ends[dir];
    const dst = &c.ends[1 - dir];
    d.scheduled = false;
    if (d.queue.items.len == 0) return;

    if (!n.routable(src.host, dst.host)) {
        // A crashed sender retransmits nothing; what was on the wire is lost.
        if (src.dead) return n.dropQueue(d);
        const since = d.held_since orelse now;
        d.held_since = since;
        if (now - since >= give_up_ns) {
            if (src.broken == null) src.broken = .timed_out;
            n.dropQueue(d);
            n.hosts[src.host].dirty = true;
            return;
        }
        d.scheduled = true;
        n.schedule(now + d.rto, .{ .deliver = .{ .conn = c, .dir = dir } });
        d.rto = @min(d.rto * 2, max_rto);
        return;
    }
    d.held_since = null;
    d.rto = min_rto;

    if (dst.dead) {
        // The host came back without this connection and answers with a reset.
        if (!src.dead and src.broken == null) src.broken = .reset;
        n.dropQueue(d);
        n.hosts[src.host].dirty = true;
        return;
    }

    var bytes: usize = 0;
    while (d.queue.items.len > 0 and d.queue.items[0].at <= now) {
        const s = d.queue.orderedRemove(0);
        defer n.gpa.free(s.bytes);
        switch (s.kind) {
            .data => {
                d.in_flight -= s.bytes.len;
                if (dst.closed) {
                    // Data for a closed socket: reset.
                    if (src.broken == null) src.broken = .reset;
                    n.dropQueue(d);
                    break;
                }
                if (!dst.shut_read and dst.broken == null) {
                    dst.recv.appendSlice(n.gpa, s.bytes) catch oom();
                    bytes += s.bytes.len;
                }
            },
            .fin => dst.fin_received = true,
            .rst => {
                if (dst.broken == null) dst.broken = .reset;
                dst.recv.clearAndFree(n.gpa);
            },
        }
    }
    n.hosts[dst.host].dirty = true;
    n.hosts[src.host].dirty = true;
    fired.append(n.gpa, .{ .conn = c.id, .host = dst.host, .bytes = bytes }) catch oom();
    if (d.queue.items.len > 0) {
        d.scheduled = true;
        n.schedule(d.queue.items[0].at, .{ .deliver = .{ .conn = c, .dir = dir } });
    }
}

/// Swarm: cut a random host off from every other for a while, then restore it.
fn weather(n: *Net, now: u64) void {
    if (!n.faults.weather) return; // healed
    var had = false;
    var i: usize = 0;
    while (i < n.cuts.items.len) {
        if (n.cuts.items[i].weather) {
            _ = n.cuts.orderedRemove(i);
            had = true;
        } else i += 1;
    }
    if (!had) {
        const h: u16 = @intCast(n.prng.below(n.hosts.len));
        // Links the scenario has cut too: `unpartition` must not end the weather early.
        for (0..n.hosts.len) |o| if (o != h) {
            n.cuts.append(n.gpa, .{ .a = h, .b = @intCast(o), .weather = true }) catch oom();
        };
    }
    n.schedule(now + 10 * ns_per_ms + n.prng.below(2 * ns_per_s), .weather);
}

pub fn takeDirty(n: *Net, h: usize) bool {
    const d = n.hosts[h].dirty;
    n.hosts[h].dirty = false;
    return d;
}

fn oom() noreturn {
    @panic("norn: out of memory");
}
