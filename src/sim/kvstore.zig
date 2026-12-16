//! Workload `kv` (M5, the launch demo): the replicated key-value store in
//! `examples/kv/kv.zig`, three nodes and three clients, under a nemesis that isolates
//! and crashes nodes. The store's code is unchanged; norn only supplies its `Io`.
//!
//! Checks (each key has one writer, which writes 1, 2, 3, ... in order):
//! - Every read is linearizable. A read of key k that starts after the write of v to k
//!   was acknowledged must return at least v (else: a stale read). It must not return a
//!   value whose write had not started when the read returned (else: a value from
//!   nowhere).
//! - After the faults stop, every client finishes (liveness), and a final read of each
//!   key returns the last acknowledged write (no lost writes).
//!
//! Bugs (`--bug NAME`; `--buggy` means `stale-reads`), both found in real systems:
//! - `stale-reads`: the leader answers reads from local state (`kv.Bugs.local_reads`).
//! - `no-fsync`: the Raft state is never fsynced (`kv.Bugs.no_fsync`).

const std = @import("std");
const Io = std.Io;
const norn = @import("norn");
const kv = @import("kv");

pub const hosts: []const []const u8 = &.{ "n1", "n2", "n3", "c1", "c2", "c3" };
const node_names = hosts[0..3];

const nodes = [_]kv.Node{
    .{ .host = "n1", .peer_port = 7000, .client_port = 7001 },
    .{ .host = "n2", .peer_port = 7000, .client_port = 7001 },
    .{ .host = "n3", .peer_port = 7000, .client_port = 7001 },
};

pub const Bug = enum { none, @"stale-reads", @"no-fsync" };

pub var buggy = false;
pub var bug: Bug = .none;

fn bugs() kv.Bugs {
    const b: Bug = if (bug != .none) bug else if (buggy) .@"stale-reads" else .none;
    return .{ .local_reads = b == .@"stale-reads", .no_fsync = b == .@"no-fsync" };
}

const writers = 2;
const writes_per_client = 40;
const reads_per_write = 2;
/// How long the nemesis runs before the final heal.
const chaos_ms = 15_000;

const Violation = struct {
    err: anyerror,
    client: []const u8,
    key: u32,
    got: u64,
    /// Lowest acceptable value, and when its write was acknowledged.
    lo: u64,
    lo_at: Io.Timestamp,
    /// Highest acceptable value.
    hi: u64,
    at: Io.Timestamp,
};

const Action = struct { kind: enum { isolate, crash }, node: u8, at_ms: u64, for_ms: u64 };

const State = struct {
    invoked: [writers]u64 = @splat(0),
    acked: [writers]u64 = @splat(0),
    acked_at: [writers]Io.Timestamp = @splat(.zero),
    reads: u64 = 0,
    retries: u64 = 0,
    writers_done: u32 = 0,
    reader_done: bool = false,
    final_checked: bool = false,
    node_restarts: [3]u32 = @splat(0),
    node_error: [3]?anyerror = @splat(null),
    violation: ?Violation = null,
    plan: [16]Action = undefined,
    plan_len: usize = 0,
};

var state: State = .{};

/// Each node incarnation allocates from its own arena: a crash stops a node's tasks
/// where they are, without running its `defer`s, so the scenario frees what it used.
var arenas: [3]?std.heap.ArenaAllocator = @splat(null);

fn freshArena(i: usize) std.mem.Allocator {
    if (arenas[i]) |*a| a.deinit();
    arenas[i] = .init(std.heap.smp_allocator);
    return arenas[i].?.allocator();
}

/// What the host runs: the node, restarted after a fatal error (a disk error makes a
/// node stop rather than answer without durable state), like a service manager would.
fn node(io: Io, i: u8, gpa: std.mem.Allocator) Io.Cancelable!void {
    while (true) {
        kv.serve(io, gpa, .{ .nodes = &nodes, .self = i, .bugs = bugs() }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => |e| {
                state.node_restarts[i] += 1;
                state.node_error[i] = e;
            },
        };
        try io.sleep(.fromMilliseconds(500), .awake);
    }
}

fn violate(v: Violation) void {
    if (state.violation == null) state.violation = v;
}

fn checkedGet(io: Io, c: *kv.Client, name: []const u8, key: u32) Io.Cancelable!void {
    const lo = state.acked[key];
    const lo_at = state.acked_at[key];
    const v = try c.get(key);
    const hi = state.invoked[key];
    state.retries += c.retries;
    c.retries = 0;
    state.reads += 1;
    const err: ?anyerror = if (v < lo) error.StaleRead else if (v > hi) error.ReadOfUnwrittenValue else null;
    if (err) |e| violate(.{
        .err = e,
        .client = name,
        .key = key,
        .got = v,
        .lo = lo,
        .lo_at = lo_at,
        .hi = hi,
        .at = .now(io, .awake),
    });
}

fn pause(io: Io, max_ms: u8) Io.Cancelable!void {
    var r: [1]u8 = undefined;
    io.random(&r);
    try io.sleep(.fromMilliseconds(r[0] % max_ms), .awake);
}

fn randomKey(io: Io) u32 {
    var r: [1]u8 = undefined;
    io.random(&r);
    return r[0] % writers;
}

fn writer(io: Io, id: u32, name: []const u8) Io.Cancelable!void {
    var c: kv.Client = .init(io, &nodes, id);
    defer c.deinit();
    defer state.retries += c.retries;
    for (1..writes_per_client + 1) |seq| {
        state.invoked[id] = seq;
        try c.put(id, seq);
        state.retries += c.retries;
        c.retries = 0;
        state.acked[id] = seq;
        state.acked_at[id] = .now(io, .awake);
        for (0..reads_per_write) |_| {
            try checkedGet(io, &c, name, randomKey(io));
            try pause(io, 30);
        }
    }
    state.writers_done += 1;
}

/// A client that only reads, as a dashboard or a cache would.
fn reader(io: Io, id: u32, name: []const u8) Io.Cancelable!void {
    var c: kv.Client = .init(io, &nodes, id);
    defer c.deinit();
    defer state.retries += c.retries;
    while (state.writers_done < writers) {
        try checkedGet(io, &c, name, randomKey(io));
        try pause(io, 30);
    }
    state.reader_done = true;
}

fn finalCheck(io: Io) Io.Cancelable!void {
    var c: kv.Client = .init(io, &nodes, writers + 1);
    defer c.deinit();
    for (0..writers) |k| {
        const v = try c.get(@intCast(k));
        if (v != state.acked[k]) violate(.{
            .err = error.LostWrite,
            .client = "final read",
            .key = @intCast(k),
            .got = v,
            .lo = state.acked[k],
            .lo_at = state.acked_at[k],
            .hi = state.invoked[k],
            .at = .now(io, .awake),
        });
    }
    state.final_checked = true;
}

pub fn scenario(w: *norn.World) !void {
    state = .{};
    origin_awake = Io.Timestamp.now(w.io("c1"), .awake).nanoseconds;
    defer for (&arenas) |*a| if (a.*) |*x| {
        x.deinit();
        a.* = null;
    };

    // The nemesis plan, all from the seed: one fault at a time, a node cut off from the
    // other nodes (clients still reach it) or a node crashed, then a pause.
    var prng: std.Random.DefaultPrng = .init(w.seed() ^ 0x6b76);
    const r = prng.random();
    var t: u64 = r.intRangeLessThan(u64, 300, 1500);
    while (state.plan_len < state.plan.len) {
        const len = r.intRangeLessThan(u64, 300, 5000);
        if (t + len > chaos_ms) break;
        state.plan[state.plan_len] = .{
            .kind = if (r.boolean()) .isolate else .crash,
            .node = r.uintLessThan(u8, 3),
            .at_ms = t,
            .for_ms = len,
        };
        state.plan_len += 1;
        t += len + r.intRangeLessThan(u64, 200, 2000);
    }

    for (0..3) |i| try w.spawn(node_names[i], node, .{ w.io(node_names[i]), @as(u8, @intCast(i)), freshArena(i) });
    try w.spawn("c1", writer, .{ w.io("c1"), 0, "c1" });
    try w.spawn("c2", writer, .{ w.io("c2"), 1, "c2" });
    try w.spawn("c3", reader, .{ w.io("c3"), 2, "c3" });

    var now_ms: u64 = 0;
    for (state.plan[0..state.plan_len]) |a| {
        try advance(w, &now_ms, a.at_ms);
        const name = node_names[a.node];
        switch (a.kind) {
            .isolate => {
                var others: [2][]const u8 = undefined;
                var n: usize = 0;
                for (node_names, 0..) |o, j| if (j != a.node) {
                    others[n] = o;
                    n += 1;
                };
                try w.partition(&.{name}, &others);
                try advance(w, &now_ms, a.at_ms + a.for_ms);
                w.heal();
            },
            .crash => {
                try w.crash(name);
                try advance(w, &now_ms, a.at_ms + a.for_ms);
                try w.restart(name, node, .{ w.io(name), a.node, freshArena(a.node) });
            },
        }
    }
    try advance(w, &now_ms, chaos_ms);
    w.heal();

    w.runUntil(clientsDone, .fromSeconds(120)) catch |err| switch (err) {
        error.Timeout, error.Deadlock => return error.ClientsStuck,
        else => |e| return e,
    };
    if (state.violation) |v| return v.err;
    try w.spawn("c3", finalCheck, .{w.io("c3")});
    w.runUntil(finalDone, .fromSeconds(30)) catch |err| switch (err) {
        error.Timeout, error.Deadlock => return error.ClientsStuck,
        else => |e| return e,
    };
    if (state.violation) |v| return v.err;
}

/// Runs to `to_ms`, stopping at the first violation so the report shows that moment.
fn advance(w: *norn.World, now_ms: *u64, to_ms: u64) !void {
    if (to_ms > now_ms.*) {
        const d: Io.Duration = .fromMilliseconds(@intCast(to_ms - now_ms.*));
        w.runUntil(hasViolation, d) catch |err| switch (err) {
            error.Timeout => {},
            error.Deadlock => try w.runFor(d), // nothing can happen; let the time pass
            else => |e| return e,
        };
    }
    now_ms.* = @max(now_ms.*, to_ms);
    if (state.violation) |v| return v.err;
}

fn hasViolation() bool {
    return state.violation != null;
}

fn clientsDone() bool {
    return state.violation != null or (state.writers_done == writers and state.reader_done);
}

fn finalDone() bool {
    return state.violation != null or state.final_checked;
}

pub fn summary(out: *Io.Writer) Io.Writer.Error!void {
    var acked: u64 = 0;
    for (state.acked) |a| acked += a;
    var restarts: u32 = 0;
    for (state.node_restarts) |n| restarts += n;
    try out.print("{d} writes acknowledged, {d} reads checked, {d} client retries, {d} node restarts after errors", .{
        acked, state.reads, state.retries, restarts,
    });
    for (state.node_error, 0..) |e, i| if (e) |err| try out.print("\n  {s} stopped {d} times, last on error.{t}", .{
        node_names[i], state.node_restarts[i], err,
    });
    try out.writeAll("\n  nemesis:");
    for (state.plan[0..state.plan_len]) |a| try out.print(" {t} {s} at {d}ms for {d}ms;", .{
        a.kind, node_names[a.node], a.at_ms, a.for_ms,
    });
    if (state.violation) |v| {
        try out.print("\n  {s} read k{d} = {d} at t={f}", .{ v.client, v.key, v.got, ms(v.at) });
        switch (v.err) {
            error.StaleRead, error.LostWrite => try out.print(", but the write k{d} = {d} was acknowledged at t={f}", .{ v.key, v.lo, ms(v.lo_at) }),
            else => try out.print(", but no write of a value above {d} had started", .{v.hi}),
        }
    }
}

/// Virtual time since the clock origin is meaningless to a reader; show it from the
/// start of the world, which is what the trace shows.
fn ms(t: Io.Timestamp) Io.Duration {
    return .fromNanoseconds(t.nanoseconds - origin_awake);
}

var origin_awake: i96 = 0;
