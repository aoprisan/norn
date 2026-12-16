//! The simulation runner. Until M4 it runs a built-in workload: a small bank with a
//! worker pool, a request queue, two clients and an auditor, spread over three hosts. It
//! exercises every M1 feature: tasks, groups, cancelation, mutex, queue, events with
//! timeouts, sleep and randomness.
//!
//!   norn-sim --seeds N           run N seeds
//!   norn-sim --seed 0xX          run one seed and print its report
//!   norn-sim --self-test         run every seed twice; trace hashes must match
//!   norn-sim --buggy             release the lock in the middle of a transfer (to see a
//!                                failure found and replayed)

const std = @import("std");
const Io = std.Io;
const norn = @import("norn");

const hosts: []const []const u8 = &.{ "server", "client-a", "client-b" };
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
    buggy: bool = false,

    fn total(b: *const Bank) i64 {
        var sum: i64 = 0;
        for (b.accounts) |a| sum += a;
        return sum;
    }
};

var bank: Bank = .{};

fn worker(io: Io, b: *Bank) Io.Cancelable!void {
    while (true) {
        const req = b.queue.getOne(io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => |e| return e,
        };
        try b.mutex.lock(io);
        const from = b.accounts[req.from];
        if (b.buggy) {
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

fn scenario(w: *norn.World) !void {
    const buggy = bank.buggy;
    bank = .{ .buggy = buggy };
    bank.queue = .init(&bank.queue_buf);
    try w.spawn("server", server, .{ w.io("server"), &bank });
    try w.spawn("server", auditor, .{ w.io("server"), &bank });
    try w.spawn("client-a", client, .{ w.io("client-a"), &bank });
    try w.spawn("client-b", client, .{ w.io("client-b"), &bank });
    try w.runUntil(finished, .fromSeconds(60));
    if (bank.served != 2 * requests_per_client) return error.LostRequests;
    if (bank.total() != n_accounts * initial_balance) return error.MoneyNotConserved;
}

const Options = struct {
    seeds: norn.Seeds = .{ .count = 100 },
    one_seed: bool = false,
    self_test: bool = false,
    faults: norn.Faults = .none,
};

fn parseArgs(args: []const []const u8, out: *Io.Writer) !Options {
    var o: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--seeds")) {
            i += 1;
            if (i >= args.len) return usage(out);
            o.seeds.count = std.fmt.parseInt(u32, args[i], 0) catch return usage(out);
        } else if (std.mem.eql(u8, a, "--seed")) {
            i += 1;
            if (i >= args.len) return usage(out);
            o.seeds = .{ .first = std.fmt.parseInt(u64, args[i], 0) catch return usage(out), .count = 1 };
            o.one_seed = true;
        } else if (std.mem.eql(u8, a, "--self-test")) {
            o.self_test = true;
        } else if (std.mem.eql(u8, a, "--buggy")) {
            bank.buggy = true;
        } else if (std.mem.eql(u8, a, "--faults")) {
            i += 1;
            if (i >= args.len) return usage(out);
            o.faults = std.meta.stringToEnum(norn.Faults, args[i]) orelse return usage(out);
        } else if (std.mem.eql(u8, a, "--trace")) {
            try out.writeAll("--trace: trace files arrive in M4; the report printed on failure has the trace tail\n");
            return error.Usage;
        } else return usage(out);
    }
    return o;
}

fn usage(out: *Io.Writer) error{ Usage, WriteFailed } {
    try out.writeAll("usage: norn-sim [--seeds N] [--seed X] [--self-test] [--faults none|swarm] [--buggy]\n");
    return error.Usage;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    var out_buf: [4096]u8 = undefined;
    var fw = Io.File.stdout().writer(init.io, &out_buf);
    const out = &fw.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const opts = parseArgs(args, out) catch |err| switch (err) {
        error.Usage => return 2,
        else => |e| return e,
    };

    var digest: std.hash.Wyhash = .init(0);
    for (0..opts.seeds.count) |i| {
        const seed = opts.seeds.get(@intCast(i));
        const runs: usize = if (opts.self_test) 2 else 1;
        var hashes: [2]u64 = undefined;
        for (hashes[0..runs]) |*h| {
            const w = try norn.World.init(gpa, .{ .seed = seed, .hosts = hosts, .faults = opts.faults });
            defer w.deinit();
            scenario(w) catch |err| {
                try out.print("seed 0x{x:0>16} FAIL: error.{t}\n", .{ seed, err });
                try w.writeReport(out);
                try out.print("replay: zig build sim -- --seed 0x{x:0>16}{s}\n", .{
                    seed, if (bank.buggy) " --buggy" else "",
                });
                return 1;
            };
            h.* = w.traceHash();
            if (opts.one_seed and h == &hashes[0]) {
                try out.print("seed 0x{x:0>16} ok: {d} transfers, {d} client timeouts, trace hash 0x{x:0>16}\n", .{
                    seed, bank.served, bank.timeouts, h.*,
                });
            }
        }
        if (opts.self_test and hashes[0] != hashes[1]) {
            try out.print("seed 0x{x:0>16} NOT DETERMINISTIC: trace hash 0x{x:0>16} then 0x{x:0>16}\n", .{
                seed, hashes[0], hashes[1],
            });
            return 1;
        }
        var le: [8]u8 = undefined;
        std.mem.writeInt(u64, &le, hashes[0], .little);
        digest.update(&le);
    }
    try out.print("{d} seeds ok{s}, digest 0x{x:0>16}\n", .{
        opts.seeds.count, if (opts.self_test) " (each run twice, trace hashes equal)" else "", digest.final(),
    });
    return 0;
}
