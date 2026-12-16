//! Workload `bank` (M1): a worker pool, a request queue, two clients and an auditor,
//! spread over three hosts. It exercises tasks, groups, cancelation, mutex, queue, events
//! with timeouts, sleep and randomness. `--buggy` releases the lock in the middle of a
//! transfer.

const std = @import("std");
const Io = std.Io;
const norn = @import("norn");

pub const hosts: []const []const u8 = &.{ "server", "client-a", "client-b" };
const n_accounts = 8;
const initial_balance = 1000;
const requests_per_client = 40;

const Request = struct {
    from: u8,
    to: u8,
    amount: i64,
    done: *Io.Event,
};

const Bank = struct {
    accounts: [n_accounts]i64 = @splat(initial_balance),
    mutex: Io.Mutex = .init,
    queue_buf: [8]Request = undefined,
    queue: Io.Queue(Request) = undefined,
    stop: Io.Event = .unset,
    clients_left: u32 = 2,
    served: u32 = 0,
    timeouts: u32 = 0,
    server_done: bool = false,
    auditor_done: bool = false,

    fn total(b: *const Bank) i64 {
        var sum: i64 = 0;
        for (b.accounts) |a| sum += a;
        return sum;
    }
};

var bank: Bank = .{};

/// Release the lock in the middle of a transfer, to see a failure found and replayed.
pub var buggy = false;

fn worker(io: Io, b: *Bank) Io.Cancelable!void {
    while (true) {
        const req = b.queue.getOne(io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => |e| return e,
        };
        try b.mutex.lock(io);
        const from = b.accounts[req.from];
        if (buggy) {
            // Bug on purpose: give up the lock while "writing to disk", then write back
            // a balance that may be stale.
            b.mutex.unlock(io);
            try io.sleep(.fromMicroseconds(5), .awake);
            try b.mutex.lock(io);
        } else {
            try io.sleep(.fromMicroseconds(5), .awake);
        }
        b.accounts[req.from] = from - req.amount;
        b.accounts[req.to] += req.amount;
        b.served += 1;
        b.mutex.unlock(io);
        req.done.set(io);
    }
}

fn server(io: Io, b: *Bank) !void {
    var pool: Io.Group = .init;
    for (0..3) |_| pool.async(io, worker, .{ io, b });
    try pool.await(io);
    b.server_done = true;
}

fn client(io: Io, b: *Bank) !void {
    for (0..requests_per_client) |_| {
        var r: [4]u8 = undefined;
        io.random(&r);
        var done: Io.Event = .unset;
        try b.queue.putOne(io, .{
            .from = r[0] % n_accounts,
            .to = r[1] % n_accounts,
            .amount = r[2] % 50,
            .done = &done,
        });
        done.waitTimeout(io, .{ .duration = .{ .raw = .fromMicroseconds(40), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {
                b.timeouts += 1;
                try done.wait(io); // `done` lives on this stack: wait before reusing it
            },
            error.Canceled => |e| return e,
        };
        try io.sleep(.fromMicroseconds(r[3] % 100), .awake);
    }
    b.clients_left -= 1;
    if (b.clients_left == 0) {
        b.queue.close(io);
        b.stop.set(io);
    }
}

fn auditor(io: Io, b: *Bank) !void {
    while (true) {
        b.stop.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {
                try b.mutex.lock(io);
                defer b.mutex.unlock(io);
                if (b.total() != n_accounts * initial_balance) return error.MoneyNotConserved;
                continue;
            },
            error.Canceled => |e| return e,
        };
        break;
    }
    b.auditor_done = true;
}

fn finished() bool {
    return bank.server_done and bank.auditor_done;
}

pub fn scenario(w: *norn.World) !void {
    bank = .{};
    bank.queue = .init(&bank.queue_buf);
    try w.spawn("server", server, .{ w.io("server"), &bank });
    try w.spawn("server", auditor, .{ w.io("server"), &bank });
    try w.spawn("client-a", client, .{ w.io("client-a"), &bank });
    try w.spawn("client-b", client, .{ w.io("client-b"), &bank });
    try w.runUntil(finished, .fromSeconds(60));
    if (bank.served != 2 * requests_per_client) return error.LostRequests;
    if (bank.total() != n_accounts * initial_balance) return error.MoneyNotConserved;
}

pub fn summary(out: *Io.Writer) Io.Writer.Error!void {
    try out.print("{d} transfers, {d} client timeouts", .{ bank.served, bank.timeouts });
}
