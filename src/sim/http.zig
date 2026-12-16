//! Workload `http`: an HTTP/1.1 order service written against plain `std.Io` and
//! `std.http`, run as unchanged `main` functions (`World.spawnMain`), the way a web
//! framework's server would run inside norn.
//!
//! The server listens with `std.Io.net`, serves each connection in an `io.concurrent`
//! task with `std.http.Server` (keep-alive), and hands every order to a background worker
//! through an `Io.Queue`. The worker applies it under an `Io.Mutex` and signals the
//! handler with an `Io.Event`. Clients POST JSON orders with an `Idempotency-Key` using
//! `std.http.Client`, give up on an attempt after a timeout (`Io.Select` racing the
//! request against a sleep) and retry on resets, timeouts and 409s. Partitions cut
//! clients off from the server while orders are in flight.
//!
//! Checks: no order is applied twice; after `heal`, every order gets an answer; the
//! final balance is the sum of all orders.
//!
//! Done right, the handler records the key as pending before handing the order to the
//! worker, and the worker records it as done in the same critical section that applies
//! it, so a retry arriving meanwhile gets 409 and comes back later. `--buggy` applies the
//! order first and records the key afterwards: a retry that arrives in between (the
//! client timed out while the order sat in the queue) is applied a second time.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const http = std.http;
const norn = @import("norn");

pub const hosts: []const []const u8 = &.{ "srv", "c1", "c2", "c3" };

/// The server records an order's key only after applying it.
pub var buggy = false;

const port = 8080;
const clients = 3;
const orders = 12;
/// A client abandons an attempt after this long and retries.
const attempt_timeout_ms = 400;

const State = struct {
    /// How many times the worker applied each order. Lives outside the server, like the
    /// effect of a payment would.
    applied: [clients][orders]u8 = @splat(@splat(0)),
    /// Orders a client saw answered with 200.
    acked: [clients]u32 = @splat(0),
    balance: i64 = 0,
    attempts: u32 = 0,
    timeouts: u32 = 0,
    errors: u32 = 0,
    conflicts: u32 = 0,
    violation: ?Violation = null,
    cuts: [2]Cut = undefined,
};

const Cut = struct { client: u32, at_ms: u64, ms: u64 };
const Violation = struct { err: anyerror, client: u32, seq: u32 };

var state: State = .{};

const srv_log = std.log.scoped(.orders);
const cl_log = std.log.scoped(.client);

fn violate(err: anyerror, c: u32, seq: u32) void {
    if (state.violation == null) state.violation = .{ .err = err, .client = c, .seq = seq };
}

fn amountOf(c: u32, seq: u32) i64 {
    return @as(i64, c + 1) * 100 + seq;
}

const Order = struct { client: u32, seq: u32, amount: i64 };
const Reply = struct { client: u32, seq: u32, balance: i64 };

// --- server ----------------------------------------------------------------------------

const App = struct {
    io: Io,
    gpa: std.mem.Allocator,
    /// Guards `keys` and `balance`; the worker holds it for a whole "transaction".
    mutex: Io.Mutex = .init,
    keys: std.StringHashMapUnmanaged(Entry) = .empty,
    balance: i64 = 0,
    jobs: Io.Queue(*Job),
};

const Entry = union(enum) { pending, done: Reply };

const Job = struct {
    key: []const u8,
    order: Order,
    done: Io.Event = .unset,
    reply: Reply = undefined,
};

pub fn serverMain(init: std.process.Init) !void {
    const io = init.io;
    var job_buf: [16]*Job = undefined;
    var app: App = .{ .io = io, .gpa = init.gpa, .jobs = .init(&job_buf) };
    _ = try io.concurrent(worker, .{&app});
    const addr: net.IpAddress = .{ .ip4 = .unspecified(port) };
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    while (true) {
        const s = server.accept(io) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        _ = try io.concurrent(serveConn, .{ &app, s });
    }
}

fn serveConn(app: *App, s: net.Stream) void {
    const io = app.io;
    defer s.close(io);
    var rbuf: [4096]u8 = undefined;
    var wbuf: [1024]u8 = undefined;
    var sr = s.reader(io, &rbuf);
    var sw = s.writer(io, &wbuf);
    var server: http.Server = .init(&sr.interface, &sw.interface);
    while (true) {
        var req = server.receiveHead() catch return;
        const keep_alive = req.head.keep_alive;
        handle(app, &req) catch return;
        if (!keep_alive) return;
    }
}

fn handle(app: *App, req: *http.Server.Request) !void {
    const io = app.io;
    if (req.head.method != .POST or !std.mem.eql(u8, req.head.target, "/orders"))
        return req.respond("not found\n", .{ .status = .not_found });
    // Copied: reading the body may reuse the buffer the head is in.
    var key_buf: [32]u8 = undefined;
    const key = blk: {
        var it = req.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "idempotency-key")) {
            if (h.value.len > key_buf.len) break;
            @memcpy(key_buf[0..h.value.len], h.value);
            break :blk key_buf[0..h.value.len];
        };
        return req.respond("missing Idempotency-Key\n", .{ .status = .bad_request });
    };
    const len = req.head.content_length orelse return req.respond("missing body\n", .{ .status = .length_required });
    var body: [256]u8 = undefined;
    if (len > body.len) return req.respond("body too large\n", .{ .status = .payload_too_large });
    var tbuf: [64]u8 = undefined;
    const r = req.readerExpectNone(&tbuf);
    try r.readSliceAll(body[0..len]);
    var parse_mem: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&parse_mem);
    const order = std.json.parseFromSliceLeaky(Order, fba.allocator(), body[0..len], .{}) catch
        return req.respond("bad order\n", .{ .status = .bad_request });
    if (order.client >= clients or order.seq >= orders)
        return req.respond("bad order\n", .{ .status = .bad_request });

    {
        try app.mutex.lock(io);
        defer app.mutex.unlock(io);
        if (app.keys.get(key)) |e| switch (e) {
            .done => |reply| return respondReply(req, reply),
            .pending => {
                srv_log.warn("{s}: still in progress, 409", .{key});
                return req.respond("in progress\n", .{ .status = .conflict });
            },
        };
        if (!buggy) try app.keys.put(app.gpa, try app.gpa.dupe(u8, key), .pending);
    }

    var job: Job = .{ .key = key, .order = order };
    // Uncancelable: the worker writes to `job`, which lives on this stack.
    try app.jobs.putOne(io, &job);
    job.done.waitUncancelable(io);

    if (buggy) {
        app.mutex.lockUncancelable(io);
        defer app.mutex.unlock(io);
        try app.keys.put(app.gpa, try app.gpa.dupe(u8, key), .{ .done = job.reply });
    }
    return respondReply(req, job.reply);
}

fn respondReply(req: *http.Server.Request, reply: Reply) !void {
    var buf: [128]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{{\"client\":{d},\"seq\":{d},\"balance\":{d}}}", .{
        reply.client, reply.seq, reply.balance,
    });
    return req.respond(text, .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
}

/// Applies queued orders one at a time. Waiting in the queue and the random delay are
/// what make clients time out and retry while their order is still in flight.
fn worker(app: *App) void {
    const io = app.io;
    while (true) {
        const job = app.jobs.getOne(io) catch return;
        var r: [2]u8 = undefined;
        io.random(&r);
        io.sleep(.fromMilliseconds(r[0] % 200), .awake) catch return;
        app.mutex.lockUncancelable(io);
        defer app.mutex.unlock(io);
        // The write itself takes time, under the lock.
        io.sleep(.fromMilliseconds(r[1] % 20), .awake) catch {};
        const o = job.order;
        app.balance += o.amount;
        state.balance += o.amount;
        state.applied[o.client][o.seq] += 1;
        if (state.applied[o.client][o.seq] > 1) violate(error.DoubleApply, o.client, o.seq);
        job.reply = .{ .client = o.client, .seq = o.seq, .balance = app.balance };
        srv_log.info("{s}: applied {d}, balance {d}", .{ job.key, o.amount, app.balance });
        if (!buggy) app.keys.getPtr(job.key).?.* = .{ .done = job.reply };
        job.done.set(io);
    }
}

// --- client ----------------------------------------------------------------------------

pub fn clientMain(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const id = try std.fmt.parseInt(u32, args[1], 10);
    var hc: http.Client = .{ .allocator = init.gpa, .io = io };
    defer hc.deinit();
    for (0..orders) |i| {
        const seq: u32 = @intCast(i);
        var key_buf: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "c{d}-{d}", .{ id, seq });
        var body_buf: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"client\":{d},\"seq\":{d},\"amount\":{d}}}", .{
            id, seq, amountOf(id, seq),
        });
        var backoff: i64 = 50;
        while (true) {
            state.attempts += 1;
            const outcome = try attempt(io, &hc, key, body);
            switch (outcome) {
                .ok => |reply| {
                    if (reply.client != id or reply.seq != seq) violate(error.WrongReply, id, seq);
                    state.acked[id] += 1;
                    break;
                },
                .conflict => state.conflicts += 1,
                .timeout => {
                    state.timeouts += 1;
                    cl_log.warn("{s}: no answer in {d}ms, retrying", .{ key, attempt_timeout_ms });
                },
                .failed => |err| {
                    state.errors += 1;
                    cl_log.err("{s}: error.{t}, retrying", .{ key, err });
                },
            }
            try io.sleep(.fromMilliseconds(backoff), .awake);
            backoff = @min(backoff * 2, 2000);
        }
    }
}

const Outcome = union(enum) { ok: Reply, conflict, timeout, failed: anyerror };

/// One request, abandoned (canceled) if it takes longer than `attempt_timeout_ms`.
fn attempt(io: Io, hc: *http.Client, key: []const u8, body: []const u8) Io.Cancelable!Outcome {
    const U = union(enum) { reply: anyerror!Outcome, timeout: Io.Cancelable!void };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(io, &buf);
    sel.concurrent(.reply, post, .{ hc, key, body }) catch |err| return .{ .failed = err };
    sel.concurrent(.timeout, Io.sleep, .{ io, .fromMilliseconds(attempt_timeout_ms), .awake }) catch |err| {
        sel.cancelDiscard();
        return .{ .failed = err };
    };
    const first = sel.await() catch |err| {
        sel.cancelDiscard();
        return err;
    };
    sel.cancelDiscard();
    return switch (first) {
        .reply => |r| r catch |err| switch (err) {
            error.Canceled => error.Canceled,
            else => .{ .failed = err },
        },
        .timeout => .timeout,
    };
}

/// One POST through `std.http.Client`'s request API. Not `fetch`: in 0.17.1, a read error
/// in a content-length response body leaves `bodyErr()` null and `fetch` unwraps it, a
/// panic. norn found this with a reset (or a timeout cancel) in the middle of a body.
fn post(hc: *http.Client, key: []const u8, body: []const u8) anyerror!Outcome {
    const uri = try std.Uri.parse("http://srv:8080/orders");
    var req = try hc.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = &.{.{ .name = "Idempotency-Key", .value = key }},
    });
    defer req.deinit();
    // Also 0.17.1: when sending fails, `Request.deinit` sees a reader still in `.ready`
    // and returns the dead connection to the pool, so every later request reuses it.
    // norn found this as a client stuck forever after a reset. Never reuse a connection
    // after an error. (Runs before `deinit`, and `closing` short-circuits its read.)
    errdefer if (req.connection) |c| {
        c.closing = true;
    };
    var send_buf: [128]u8 = undefined;
    @memcpy(send_buf[0..body.len], body);
    try req.sendBodyComplete(send_buf[0..body.len]);
    var res = try req.receiveHead(&.{});
    var tbuf: [64]u8 = undefined;
    const r = res.reader(&tbuf);
    var resp_buf: [256]u8 = undefined;
    const n = try r.readSliceShort(&resp_buf);
    switch (res.head.status) {
        .ok => {},
        .conflict => return .conflict,
        else => return error.UnexpectedStatus,
    }
    var parse_mem: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&parse_mem);
    const reply = try std.json.parseFromSliceLeaky(Reply, fba.allocator(), resp_buf[0..n], .{});
    return .{ .ok = reply };
}

// --- scenario --------------------------------------------------------------------------

pub fn scenario(w: *norn.World) !void {
    state = .{};
    // Fault plan, all from the seed: two cuts between a client and the server, starting
    // while orders flow.
    var prng: std.Random.DefaultPrng = .init(w.seed());
    const r = prng.random();
    for (&state.cuts) |*c| c.* = .{
        .client = r.uintLessThan(u32, clients),
        .at_ms = r.intRangeLessThan(u64, 100, 3000),
        .ms = r.intRangeLessThan(u64, 200, 8000),
    };

    try w.spawnMain("srv", serverMain, .{ .args = &.{"orders-srv"} });
    const ids = [_][]const u8{ "0", "1", "2" };
    for (ids, 0..) |id, i| try w.spawnMain(hosts[1 + i], clientMain, .{ .args = &.{ "orders-client", id } });

    // Each cut ends with `unpartition`, which leaves the other cut and any swarm faults
    // in place; `heal` comes once, at the end, to check liveness.
    const Ev = struct { at: u64, client: u32, cut: bool };
    var plan: [4]Ev = undefined;
    for (state.cuts, 0..) |c, i| {
        plan[2 * i] = .{ .at = c.at_ms, .client = c.client, .cut = true };
        plan[2 * i + 1] = .{ .at = c.at_ms + c.ms, .client = c.client, .cut = false };
    }
    std.mem.sort(Ev, &plan, {}, struct {
        fn lt(_: void, x: Ev, y: Ev) bool {
            return x.at < y.at or (x.at == y.at and x.cut and !y.cut);
        }
    }.lt);
    var t: u64 = 0;
    for (plan) |ev| {
        try w.runFor(.fromMilliseconds(@intCast(ev.at - t)));
        t = ev.at;
        if (state.violation) |v| return v.err;
        const c: []const []const u8 = &.{hosts[1 + ev.client]};
        if (ev.cut) try w.partition(c, &.{"srv"}) else try w.unpartition(c, &.{"srv"});
    }
    w.heal();
    w.runUntil(settled, .fromSeconds(120)) catch |err| switch (err) {
        error.Timeout, error.Deadlock => return error.ClientsStuck,
        else => |e| return e,
    };
    if (state.violation) |v| return v.err;
    var total: i64 = 0;
    for (0..clients) |c| {
        if (w.exitCode(hosts[1 + c]) != 0) return error.ClientFailed;
        if (state.acked[c] != orders) return error.ClientsStuck;
        for (0..orders) |s| {
            if (state.applied[c][s] != 1) return error.OrderLost;
            total += amountOf(@intCast(c), @intCast(s));
        }
    }
    if (state.balance != total) return error.WrongBalance;
}

fn settled(w: *norn.World) bool {
    if (state.violation != null) return true;
    for (hosts[1..]) |h| if (w.exitCode(h) == null) return false;
    return true;
}

pub fn summary(out: *Io.Writer) Io.Writer.Error!void {
    var acked: u32 = 0;
    for (state.acked) |a| acked += a;
    try out.print("{d}/{d} orders acknowledged, {d} attempts ({d} timeouts, {d} errors, {d} conflicts)", .{
        acked, clients * orders, state.attempts, state.timeouts, state.errors, state.conflicts,
    });
    for (state.cuts) |c| try out.print("; c{d} cut off at {d}ms for {d}ms", .{ c.client + 1, c.at_ms, c.ms });
    if (state.violation) |v| try out.print(", error.{t}: order c{d}-{d}", .{ v.err, v.client, v.seq });
}
