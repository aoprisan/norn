//! kv: a small replicated key-value store, the program norn's launch demo tests.
//!
//! Three (or more) nodes keep a replicated log with Raft: leader election with
//! randomized timeouts, log replication with the consistency check, commit by majority
//! for entries of the leader's own term, and the term, vote and log made durable
//! (write, fsync, rename, fsync the directory) before a node answers anyone. Clients
//! send `put` and `get` to any node; followers redirect them to the leader, which answers
//! once the request is committed and applied.
//!
//! Nothing here knows about norn. The code takes an `std.Io` and an allocator like any
//! 0.17 program: `main.zig` next to this file runs the same nodes for real.
//!
//! `Bugs` switches on two mistakes real systems have shipped:
//! - `local_reads`: the leader answers reads from its own state machine without checking
//!   that it is still the leader. A leader cut off from the others keeps believing it
//!   leads, and serves stale data while a new leader takes writes. etcd and Consul did
//!   this by default until Jepsen showed it in 2014.
//! - `no_fsync`: the Raft state is written but never fsynced. A crash can then lose a
//!   vote or acknowledged log entries.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;

pub const Node = struct {
    host: []const u8,
    peer_port: u16,
    client_port: u16,
};

pub const Bugs = struct {
    local_reads: bool = false,
    no_fsync: bool = false,
};

pub const Config = struct {
    nodes: []const Node,
    self: u8,
    /// Where this node keeps its state file.
    dir: Io.Dir = .cwd(),
    tick: Io.Duration = .fromMilliseconds(20),
    heartbeat_ticks: u32 = 3,
    election_ticks_min: u32 = 8,
    election_ticks_max: u32 = 16,
    bugs: Bugs = .{},
};

pub const max_keys = 16;
pub const max_clients = 16;
const max_nodes = 7;
const max_batch = 16;
const no_node: u8 = 0xff;

pub const Op = enum(u8) { noop, put, get };

const Entry = struct {
    term: u64,
    op: Op,
    client: u32,
    seq: u64,
    key: u32,
    value: u64,

    const size = 8 + 1 + 4 + 8 + 4 + 8;

    fn encode(e: Entry, b: *[size]u8) void {
        std.mem.writeInt(u64, b[0..8], e.term, .little);
        b[8] = @backingInt(e.op);
        std.mem.writeInt(u32, b[9..13], e.client, .little);
        std.mem.writeInt(u64, b[13..21], e.seq, .little);
        std.mem.writeInt(u32, b[21..25], e.key, .little);
        std.mem.writeInt(u64, b[25..33], e.value, .little);
    }

    fn decode(b: *const [size]u8) error{BadMessage}!Entry {
        const e: Entry = .{
            .term = std.mem.readInt(u64, b[0..8], .little),
            .op = std.enums.fromInt(Op, b[8]) orelse return error.BadMessage,
            .client = std.mem.readInt(u32, b[9..13], .little),
            .seq = std.mem.readInt(u64, b[13..21], .little),
            .key = std.mem.readInt(u32, b[21..25], .little),
            .value = std.mem.readInt(u64, b[25..33], .little),
        };
        if (e.key >= max_keys or e.client >= max_clients) return error.BadMessage;
        return e;
    }
};

// ---------------------------------------------------------------------------------------
// Wire format
// ---------------------------------------------------------------------------------------

const MsgKind = enum(u8) { vote_req, vote_reply, append, append_reply };

/// One Raft message. `a`, `b`, `c` and `flag` mean, per kind:
/// vote_req: last log index, last log term. vote_reply: flag = granted.
/// append: prev index, prev term, leader commit, entries.
/// append_reply: flag = success, a = match index (on failure: follower's last index).
const PeerMsg = struct {
    kind: MsgKind,
    term: u64,
    from: u8,
    a: u64 = 0,
    b: u64 = 0,
    c: u64 = 0,
    flag: bool = false,
    n: u8 = 0,
    entries: [max_batch]Entry = undefined,

    const header_size = 1 + 8 + 1 + 8 + 8 + 8 + 1 + 1;

    fn write(m: *const PeerMsg, w: *Io.Writer) Io.Writer.Error!void {
        var h: [header_size]u8 = undefined;
        h[0] = @backingInt(m.kind);
        std.mem.writeInt(u64, h[1..9], m.term, .little);
        h[9] = m.from;
        std.mem.writeInt(u64, h[10..18], m.a, .little);
        std.mem.writeInt(u64, h[18..26], m.b, .little);
        std.mem.writeInt(u64, h[26..34], m.c, .little);
        h[34] = @intFromBool(m.flag);
        h[35] = m.n;
        try w.writeAll(&h);
        for (m.entries[0..m.n]) |e| {
            var b: [Entry.size]u8 = undefined;
            e.encode(&b);
            try w.writeAll(&b);
        }
    }

    fn read(r: *Io.Reader) !PeerMsg {
        const h = try r.takeArray(header_size);
        var m: PeerMsg = .{
            .kind = std.enums.fromInt(MsgKind, h[0]) orelse return error.BadMessage,
            .term = std.mem.readInt(u64, h[1..9], .little),
            .from = h[9],
            .a = std.mem.readInt(u64, h[10..18], .little),
            .b = std.mem.readInt(u64, h[18..26], .little),
            .c = std.mem.readInt(u64, h[26..34], .little),
            .flag = h[34] != 0,
            .n = h[35],
        };
        if (m.n > max_batch) return error.BadMessage;
        for (m.entries[0..m.n]) |*e| e.* = try Entry.decode(try r.takeArray(Entry.size));
        return m;
    }
};

pub const Status = enum(u8) { ok, not_leader, retry };

const Request = struct {
    op: Op,
    client: u32,
    seq: u64,
    key: u32,
    value: u64,

    const size = 1 + 4 + 8 + 4 + 8;
};

const Reply = struct {
    status: Status,
    leader: u8 = no_node,
    value: u64 = 0,

    const size = 1 + 1 + 8;
};

// ---------------------------------------------------------------------------------------
// Node
// ---------------------------------------------------------------------------------------

const Role = enum { follower, candidate, leader };

/// One client connection's mailbox: the node loop puts the reply here.
const ClientConn = struct {
    buf: [2]Reply = undefined,
    replies: Io.Queue(Reply) = undefined,
};

const Event = union(enum) {
    tick,
    peer: PeerMsg,
    client: struct { conn: *ClientConn, req: Request },
};

const Pending = struct { index: u64, term: u64, conn: *ClientConn };

const Outgoing = struct { to: u8, msg: PeerMsg };

const Server = struct {
    io: Io,
    gpa: Allocator,
    config: Config,
    self: u8,

    // Durable.
    term: u64 = 0,
    voted_for: u8 = no_node,
    log: std.ArrayList(Entry) = .empty, // index i is log.items[i - 1]

    // Volatile.
    role: Role = .follower,
    leader: u8 = no_node,
    commit: u64 = 0,
    applied: u64 = 0,
    values: [max_keys]u64 = @splat(0),
    last_seq: [max_clients]u64 = @splat(0),
    ticks: u64 = 0,
    election_at: u64 = 0,
    heartbeat_at: u64 = 0,
    votes: u32 = 0,
    next: [max_nodes]u64 = @splat(1),
    match: [max_nodes]u64 = @splat(0),
    pending: std.ArrayList(Pending) = .empty,

    // Per event: durable changes are written before anything is sent.
    dirty: bool = false,
    out: std.ArrayList(Outgoing) = .empty,
    replies: std.ArrayList(struct { conn: *ClientConn, reply: Reply }) = .empty,

    inbox_buf: [64]Event = undefined,
    inbox: Io.Queue(Event) = undefined,
    outbox_buf: [max_nodes][32]PeerMsg = undefined,
    outbox: [max_nodes]Io.Queue(PeerMsg) = undefined,
    /// Every task of this node, so that stopping the node stops them all before its
    /// state is freed.
    group: Io.Group = .init,
    /// Why a helper task stopped the node.
    fatal: ?anyerror = null,

    /// A helper task hit an error the node cannot run without (e.g. its port is taken).
    fn fail(s: *Server, err: anyerror) void {
        if (s.fatal == null) s.fatal = err;
        s.inbox.close(s.io);
    }

    fn lastIndex(s: *const Server) u64 {
        return s.log.items.len;
    }

    fn termAt(s: *const Server, index: u64) u64 {
        return if (index == 0) 0 else s.log.items[@intCast(index - 1)].term;
    }

    fn majority(s: *const Server) usize {
        return s.config.nodes.len / 2 + 1;
    }

    fn resetElectionTimer(s: *Server) void {
        var r: [4]u8 = undefined;
        s.io.random(&r);
        const span = s.config.election_ticks_max - s.config.election_ticks_min + 1;
        s.election_at = s.ticks + s.config.election_ticks_min + std.mem.readInt(u32, &r, .little) % span;
    }

    fn send(s: *Server, to: u8, msg: PeerMsg) !void {
        try s.out.append(s.gpa, .{ .to = to, .msg = msg });
    }

    fn reply(s: *Server, conn: *ClientConn, r: Reply) !void {
        try s.replies.append(s.gpa, .{ .conn = conn, .reply = r });
    }

    fn becomeFollower(s: *Server, term: u64) !void {
        if (term > s.term) {
            s.term = term;
            s.voted_for = no_node;
            s.dirty = true;
        }
        if (s.role == .leader) {
            // Requests waiting for a commit may still commit under the next leader; the
            // client retries with the same sequence number, and that is deduplicated.
            for (s.pending.items) |p| try s.reply(p.conn, .{ .status = .not_leader });
            s.pending.clearRetainingCapacity();
        }
        s.role = .follower;
        s.resetElectionTimer();
    }

    fn startElection(s: *Server) !void {
        s.role = .candidate;
        s.term += 1;
        s.voted_for = s.self;
        s.leader = no_node;
        s.votes = 1;
        s.dirty = true;
        s.resetElectionTimer();
        for (0..s.config.nodes.len) |p| if (p != s.self) try s.send(@intCast(p), .{
            .kind = .vote_req,
            .term = s.term,
            .from = s.self,
            .a = s.lastIndex(),
            .b = s.termAt(s.lastIndex()),
        });
    }

    fn becomeLeader(s: *Server) !void {
        s.role = .leader;
        s.leader = s.self;
        for (&s.next, &s.match) |*n, *m| {
            n.* = s.lastIndex() + 1;
            m.* = 0;
        }
        // An entry of the new term, so that earlier entries can commit (Raft 5.4.2).
        try s.log.append(s.gpa, .{ .term = s.term, .op = .noop, .client = 0, .seq = 0, .key = 0, .value = 0 });
        s.dirty = true;
        try s.broadcast();
    }

    fn appendTo(s: *Server, p: u8) !void {
        const prev = s.next[p] - 1;
        var m: PeerMsg = .{ .kind = .append, .term = s.term, .from = s.self, .a = prev, .b = s.termAt(prev), .c = s.commit };
        const avail = s.lastIndex() - prev;
        m.n = @intCast(@min(avail, max_batch));
        for (m.entries[0..m.n], 0..) |*e, i| e.* = s.log.items[@intCast(prev + i)];
        try s.send(p, m);
    }

    fn broadcast(s: *Server) !void {
        s.heartbeat_at = s.ticks + s.config.heartbeat_ticks;
        for (0..s.config.nodes.len) |p| if (p != s.self) try s.appendTo(@intCast(p));
    }

    fn handle(s: *Server, ev: Event) !void {
        switch (ev) {
            .tick => {
                s.ticks += 1;
                if (s.role == .leader) {
                    if (s.ticks >= s.heartbeat_at) try s.broadcast();
                } else if (s.ticks >= s.election_at) try s.startElection();
            },
            .peer => |m| try s.onPeer(m),
            .client => |c| try s.onClient(c.conn, c.req),
        }
    }

    fn onPeer(s: *Server, m: PeerMsg) !void {
        if (m.from >= s.config.nodes.len or m.from == s.self) return;
        if (m.term > s.term) {
            try s.becomeFollower(m.term);
            s.leader = no_node;
        }
        switch (m.kind) {
            .vote_req => {
                const up_to_date = m.b > s.termAt(s.lastIndex()) or
                    (m.b == s.termAt(s.lastIndex()) and m.a >= s.lastIndex());
                const grant = m.term == s.term and up_to_date and
                    (s.voted_for == no_node or s.voted_for == m.from);
                if (grant) {
                    s.voted_for = m.from;
                    s.dirty = true;
                    s.resetElectionTimer();
                }
                try s.send(m.from, .{ .kind = .vote_reply, .term = s.term, .from = s.self, .flag = grant });
            },
            .vote_reply => {
                if (s.role != .candidate or m.term != s.term or !m.flag) return;
                s.votes += 1;
                if (s.votes >= s.majority()) try s.becomeLeader();
            },
            .append => try s.onAppend(m),
            .append_reply => {
                if (s.role != .leader or m.term != s.term) return;
                if (m.flag) {
                    s.match[m.from] = @max(s.match[m.from], m.a);
                    s.next[m.from] = s.match[m.from] + 1;
                    try s.advanceCommit();
                } else {
                    s.next[m.from] = @max(1, @min(s.next[m.from] - 1, m.a + 1));
                    try s.appendTo(m.from);
                }
            },
        }
    }

    fn onAppend(s: *Server, m: PeerMsg) !void {
        var r: PeerMsg = .{ .kind = .append_reply, .term = s.term, .from = s.self };
        if (m.term < s.term) return s.send(m.from, r);
        if (s.role != .follower) try s.becomeFollower(m.term);
        s.leader = m.from;
        s.resetElectionTimer();
        const prev = m.a;
        if (prev > s.lastIndex() or s.termAt(prev) != m.b) {
            r.a = @min(s.lastIndex(), prev -| 1);
            return s.send(m.from, r);
        }
        for (m.entries[0..m.n], 0..) |e, i| {
            const index = prev + 1 + i;
            if (index <= s.lastIndex()) {
                if (s.termAt(index) == e.term) continue;
                std.debug.assert(index > s.commit); // Raft never replaces committed entries
                s.log.shrinkRetainingCapacity(@intCast(index - 1));
            }
            try s.log.append(s.gpa, e);
            s.dirty = true;
        }
        const last_new = prev + m.n;
        if (m.c > s.commit) s.commit = @min(m.c, last_new);
        try s.apply();
        r.flag = true;
        r.a = last_new;
        try s.send(m.from, r);
    }

    fn advanceCommit(s: *Server) !void {
        var n = s.lastIndex();
        while (n > s.commit) : (n -= 1) {
            // Only entries of the current term commit by counting (Raft 5.4.2).
            if (s.termAt(n) != s.term) break;
            var count: usize = 1;
            for (0..s.config.nodes.len) |p| {
                if (p != s.self and s.match[p] >= n) count += 1;
            }
            if (count >= s.majority()) {
                s.commit = n;
                break;
            }
        }
        try s.apply();
    }

    fn apply(s: *Server) !void {
        while (s.applied < s.commit) {
            s.applied += 1;
            const e = s.log.items[@intCast(s.applied - 1)];
            var result: u64 = 0;
            switch (e.op) {
                .noop => {},
                .put => {
                    if (e.seq > s.last_seq[e.client]) {
                        s.values[e.key] = e.value;
                        s.last_seq[e.client] = e.seq;
                    }
                    result = e.value;
                },
                .get => result = s.values[e.key],
            }
            var i: usize = 0;
            while (i < s.pending.items.len) {
                const p = s.pending.items[i];
                if (p.index != s.applied) {
                    i += 1;
                    continue;
                }
                const same = p.term == e.term;
                try s.reply(p.conn, if (same) .{ .status = .ok, .value = result } else .{ .status = .retry });
                _ = s.pending.swapRemove(i);
            }
        }
    }

    fn onClient(s: *Server, conn: *ClientConn, req: Request) !void {
        if (s.role != .leader) return s.reply(conn, .{ .status = .not_leader, .leader = s.leader });
        if (req.op == .get and s.config.bugs.local_reads) {
            return s.reply(conn, .{ .status = .ok, .value = s.values[req.key] });
        }
        try s.log.append(s.gpa, .{ .term = s.term, .op = req.op, .client = req.client, .seq = req.seq, .key = req.key, .value = req.value });
        s.dirty = true;
        try s.pending.append(s.gpa, .{ .index = s.lastIndex(), .term = s.term, .conn = conn });
        if (s.config.nodes.len == 1) {
            s.commit = s.lastIndex();
            try s.apply();
        }
        try s.broadcast();
    }

    // --- durability ----------------------------------------------------------------

    const state_file = "raft";
    const state_tmp = "raft.tmp";
    const header_size = 8 + 1 + 4;

    /// Write the whole state to a new file, fsync it, rename it over the old one, fsync
    /// the directory: a crash leaves either the old state or the new one. A CRC32 at the
    /// end catches corruption on the way back.
    fn persist(s: *Server) !void {
        const dir = s.config.dir;
        const sync = !s.config.bugs.no_fsync;
        {
            const f = try dir.createFile(s.io, state_tmp, .{});
            defer f.close(s.io);
            var buf: [4096]u8 = undefined;
            var fw = f.writer(s.io, &buf);
            const w = &fw.interface;
            var crc: std.hash.Crc32 = .init();
            var h: [header_size]u8 = undefined;
            std.mem.writeInt(u64, h[0..8], s.term, .little);
            h[8] = s.voted_for;
            std.mem.writeInt(u32, h[9..13], @intCast(s.log.items.len), .little);
            crc.update(&h);
            w.writeAll(&h) catch return fw.err.?;
            for (s.log.items) |e| {
                var b: [Entry.size]u8 = undefined;
                e.encode(&b);
                crc.update(&b);
                w.writeAll(&b) catch return fw.err.?;
            }
            var c: [4]u8 = undefined;
            std.mem.writeInt(u32, &c, crc.final(), .little);
            w.writeAll(&c) catch return fw.err.?;
            w.flush() catch return fw.err.?;
            if (sync) try f.sync(s.io);
        }
        try dir.rename(state_tmp, dir, state_file, s.io);
        if (sync) {
            const d = try dir.openFile(s.io, ".", .{});
            defer d.close(s.io);
            try d.sync(s.io);
        }
        s.dirty = false;
    }

    /// Loads the state file. A checksum mismatch is retried, since a flipped bit may be
    /// in the copy read, not on the disk. The state read is then written back and
    /// fsynced: what the node acts on must be durable, even if the write that produced
    /// it was followed by a failed fsync before the restart.
    fn recover(s: *Server) !void {
        var attempts: u32 = 0;
        while (true) : (attempts += 1) {
            s.log.clearRetainingCapacity();
            const found = s.load() catch |err| switch (err) {
                error.CorruptState => if (attempts < 8) continue else return err,
                else => |e| return e,
            };
            if (found) try s.persist();
            return;
        }
    }

    fn load(s: *Server) !bool {
        const f = s.config.dir.openFile(s.io, state_file, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        defer f.close(s.io);
        var buf: [4096]u8 = undefined;
        var fr = f.reader(s.io, &buf);
        const r = &fr.interface;
        var crc: std.hash.Crc32 = .init();
        const h = r.takeArray(header_size) catch return error.CorruptState;
        crc.update(h);
        const term = std.mem.readInt(u64, h[0..8], .little);
        const voted_for = h[8];
        const n = std.mem.readInt(u32, h[9..13], .little);
        for (0..n) |_| {
            const b = r.takeArray(Entry.size) catch return error.CorruptState;
            crc.update(b);
            try s.log.append(s.gpa, Entry.decode(b) catch return error.CorruptState);
        }
        const c = r.takeArray(4) catch return error.CorruptState;
        if (std.mem.readInt(u32, c, .little) != crc.final()) return error.CorruptState;
        s.term = term;
        s.voted_for = voted_for;
        return true;
    }

    /// The node's event loop: everything that touches Raft state runs here, one event at
    /// a time. Durable state is written before any message or reply leaves.
    fn loop(s: *Server) !void {
        while (true) {
            const ev = s.inbox.getOne(s.io) catch |err| switch (err) {
                error.Closed => return s.fatal.?,
                error.Canceled => |e| return e,
            };
            try s.handle(ev);
            if (s.dirty) try s.persist();
            for (s.out.items) |o| _ = try s.outbox[o.to].put(s.io, &.{o.msg}, 0); // full: drop
            s.out.clearRetainingCapacity();
            for (s.replies.items) |r| _ = try r.conn.replies.put(s.io, &.{r.reply}, 0);
            s.replies.clearRetainingCapacity();
        }
    }
};

// --- tasks around the loop ---------------------------------------------------------------

fn ticker(s: *Server) Io.Cancelable!void {
    while (true) {
        try s.io.sleep(s.config.tick, .awake);
        s.inbox.putOne(s.io, .tick) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => |e| return e,
        };
    }
}

fn listen(io: Io, port: u16) !net.Server {
    const addr: net.IpAddress = .{ .ip4 = .unspecified(port) };
    return addr.listen(io, .{ .reuse_address = true });
}

fn peerListener(s: *Server) Io.Cancelable!void {
    acceptLoop(s, s.config.nodes[s.self].peer_port, peerReader) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| s.fail(e),
    };
}

fn clientListener(s: *Server) Io.Cancelable!void {
    acceptLoop(s, s.config.nodes[s.self].client_port, clientSession) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| s.fail(e),
    };
}

fn acceptLoop(s: *Server, port: u16, comptime handler: fn (*Server, net.Stream) Io.Cancelable!void) !void {
    var srv = try listen(s.io, port);
    defer srv.deinit(s.io);
    while (true) {
        const conn = try srv.accept(s.io);
        s.group.concurrent(s.io, handler, .{ s, conn }) catch |err| {
            conn.close(s.io);
            return err;
        };
    }
}

fn peerReader(s: *Server, conn: net.Stream) Io.Cancelable!void {
    defer conn.close(s.io);
    var buf: [1024]u8 = undefined;
    var r = conn.reader(s.io, &buf);
    while (true) {
        const m = PeerMsg.read(&r.interface) catch |err| switch (err) {
            error.ReadFailed => if (r.err.? == error.Canceled) return error.Canceled else return,
            else => return,
        };
        s.inbox.putOne(s.io, .{ .peer = m }) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => |e| return e,
        };
    }
}

fn peerSender(s: *Server, p: u8) Io.Cancelable!void {
    var conn: ?net.Stream = null;
    defer if (conn) |c| c.close(s.io);
    var buf: [1024]u8 = undefined;
    while (true) {
        const m = s.outbox[p].getOne(s.io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => |e| return e,
        };
        if (conn == null) {
            conn = connect(s.io, s.config.nodes[p].host, s.config.nodes[p].peer_port) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => null,
            };
        }
        const c = conn orelse continue; // unreachable: drop, Raft retries
        var w = c.writer(s.io, &buf);
        sendOne(&w.interface, &m) catch {
            c.close(s.io);
            conn = null;
            // A cancelation is delivered once. Swallowing it here would leave this task
            // in `getOne` forever, and `serve` waiting for it. (norn found this.)
            if (w.err.? == error.Canceled) return error.Canceled;
        };
    }
}

fn sendOne(w: *Io.Writer, m: *const PeerMsg) Io.Writer.Error!void {
    try m.write(w);
    try w.flush();
}

fn clientSession(s: *Server, conn: net.Stream) Io.Cancelable!void {
    defer conn.close(s.io);
    var cc: ClientConn = .{};
    cc.replies = .init(&cc.buf);
    var rbuf: [256]u8 = undefined;
    var wbuf: [64]u8 = undefined;
    var r = conn.reader(s.io, &rbuf);
    var w = conn.writer(s.io, &wbuf);
    while (true) {
        const b = r.interface.takeArray(Request.size) catch return;
        const req: Request = .{
            .op = std.enums.fromInt(Op, b[0]) orelse return,
            .client = std.mem.readInt(u32, b[1..5], .little),
            .seq = std.mem.readInt(u64, b[5..13], .little),
            .key = std.mem.readInt(u32, b[13..17], .little),
            .value = std.mem.readInt(u64, b[17..25], .little),
        };
        if (req.key >= max_keys or req.client >= max_clients or req.op == .noop) return;
        s.inbox.putOne(s.io, .{ .client = .{ .conn = &cc, .req = req } }) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => |e| return e,
        };
        // Wait for the answer even if the client is gone: the loop holds `&cc` until then.
        // Only stopping the node cancels this wait, and by then the loop is gone.
        const rep = cc.replies.getOne(s.io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => |e| return e,
        };
        var out: [Reply.size]u8 = undefined;
        out[0] = @backingInt(rep.status);
        out[1] = rep.leader;
        std.mem.writeInt(u64, out[2..10], rep.value, .little);
        w.interface.writeAll(&out) catch return;
        w.interface.flush() catch return;
    }
}

/// No connect timeout: Zig 0.17.1's `Io.Threaded` does not implement one yet (it
/// panics), so a connect into a partition waits for the OS to give up.
fn connect(io: Io, host: []const u8, port: u16) !net.Stream {
    const name = try net.HostName.init(host);
    return name.connect(io, port, .{ .mode = .stream });
}

/// Runs node `config.self` until canceled or a fatal error (a disk error: a node that
/// cannot make its state durable must stop, not answer).
pub fn serve(io: Io, gpa: Allocator, config: Config) !void {
    std.debug.assert(config.nodes.len <= max_nodes and config.self < config.nodes.len);
    const s = try gpa.create(Server);
    defer gpa.destroy(s);
    s.* = .{ .io = io, .gpa = gpa, .config = config, .self = config.self };
    defer {
        s.log.deinit(gpa);
        s.pending.deinit(gpa);
        s.out.deinit(gpa);
        s.replies.deinit(gpa);
    }
    s.inbox = .init(&s.inbox_buf);
    for (&s.outbox, &s.outbox_buf) |*q, *b| q.* = .init(b);
    try s.recover();
    s.resetElectionTimer();

    defer s.group.cancel(io);
    try s.group.concurrent(io, ticker, .{s});
    try s.group.concurrent(io, peerListener, .{s});
    try s.group.concurrent(io, clientListener, .{s});
    for (0..config.nodes.len) |p| if (p != config.self) {
        try s.group.concurrent(io, peerSender, .{ s, @as(u8, @intCast(p)) });
    };
    return s.loop();
}

// ---------------------------------------------------------------------------------------
// Client
// ---------------------------------------------------------------------------------------

/// A client that retries until it gets an answer: it follows leader hints, moves to the
/// next node on errors and timeouts, and resends a `put` with the same sequence number so
/// that the store applies it once.
pub const Client = struct {
    io: Io,
    nodes: []const Node,
    id: u32,
    seq: u64 = 0,
    target: u8 = 0,
    conn: ?net.Stream = null,
    timeout: Io.Duration = .fromMilliseconds(500),
    /// Attempts that failed (timeout, reset, not leader), for reports.
    retries: u64 = 0,

    pub fn init(io: Io, nodes: []const Node, id: u32) Client {
        return .{ .io = io, .nodes = nodes, .id = id, .target = @intCast(id % nodes.len) };
    }

    pub fn deinit(c: *Client) void {
        c.disconnect();
    }

    pub fn put(c: *Client, key: u32, value: u64) Io.Cancelable!void {
        c.seq += 1;
        _ = try c.request(.{ .op = .put, .client = c.id, .seq = c.seq, .key = key, .value = value });
    }

    pub fn get(c: *Client, key: u32) Io.Cancelable!u64 {
        return c.request(.{ .op = .get, .client = c.id, .seq = 0, .key = key, .value = 0 });
    }

    fn disconnect(c: *Client) void {
        if (c.conn) |s| s.close(c.io);
        c.conn = null;
    }

    fn request(c: *Client, req: Request) Io.Cancelable!u64 {
        while (true) {
            const r = c.attempt(req) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => blk: {
                    c.disconnect();
                    c.target = @intCast((c.target + 1) % c.nodes.len);
                    break :blk null;
                },
            };
            if (r) |rep| switch (rep.status) {
                .ok => return rep.value,
                .not_leader => {
                    c.disconnect();
                    c.target = if (rep.leader < c.nodes.len) rep.leader else @intCast((c.target + 1) % c.nodes.len);
                },
                .retry => {},
            };
            c.retries += 1;
            try c.io.sleep(.fromMilliseconds(20), .awake);
        }
    }

    fn attempt(c: *Client, req: Request) !?Reply {
        if (c.conn == null) {
            const n = c.nodes[c.target];
            c.conn = try connect(c.io, n.host, n.client_port);
        }
        const s = c.conn.?;
        var b: [Request.size]u8 = undefined;
        b[0] = @backingInt(req.op);
        std.mem.writeInt(u32, b[1..5], req.client, .little);
        std.mem.writeInt(u64, b[5..13], req.seq, .little);
        std.mem.writeInt(u32, b[13..17], req.key, .little);
        std.mem.writeInt(u64, b[17..25], req.value, .little);
        var wbuf: [64]u8 = undefined;
        var w = s.writer(c.io, &wbuf);
        w.interface.writeAll(&b) catch return w.err.?;
        w.interface.flush() catch return w.err.?;

        var got: [Reply.size]u8 = undefined;
        var have: usize = 0;
        const timeout: Io.Timeout = .{ .duration = .{ .raw = c.timeout, .clock = .awake } };
        while (have < got.len) {
            var vec = [_][]u8{got[have..]};
            const res = try c.io.operateTimeout(.{ .net_read = .{ .socket_handle = s.socket.handle, .data = &vec } }, timeout);
            const n = (try res.net_read).data_len;
            if (n == 0) return error.EndOfStream;
            have += n;
        }
        return .{
            .status = std.enums.fromInt(Status, got[0]) orelse return error.BadMessage,
            .leader = got[1],
            .value = std.mem.readInt(u64, got[2..10], .little),
        };
    }
};
