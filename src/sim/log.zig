//! Workload `log` (M2 demo): an append-only log kept in one file. Every append writes the
//! whole log to `log.tmp` and renames it over `log`, then acknowledges the record to its
//! client. The host crashes at a seed-dependent moment and restarts; recovery checks that
//! every acknowledged record is in the log, in order, and that no line is torn.
//!
//! Done right, an append is: write `log.tmp`, fsync it, rename, fsync the directory, then
//! acknowledge. `--buggy` is the naive version that skips both fsyncs. It looks correct and
//! passes every test without crashes, but a crash can keep the rename and lose the data.

const std = @import("std");
const Io = std.Io;
const norn = @import("norn");

pub const hosts: []const []const u8 = &.{"db"};

/// Skip the fsyncs.
pub var buggy = false;

const clients = 3;
const appends_per_client = 20;
const max_log = clients * appends_per_client * 16;

const Append = struct {
    record: []const u8,
    done: *Io.Event,
};

const State = struct {
    queue_buf: [4]Append = undefined,
    queue: Io.Queue(Append) = undefined,
    /// Per client: how many of its records were acknowledged. This is what the clients
    /// told the outside world, so it lives outside the crashed host.
    acked: [clients]u32 = @splat(0),
    recovered: u32 = 0,
    checked: bool = false,
    store_error: ?anyerror = null,
};

var state: State = .{};

fn store(io: Io) !void {
    var buf: [max_log]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const a = state.queue.getOne(io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => |e| return e,
        };
        @memcpy(buf[len..][0..a.record.len], a.record);
        len += a.record.len;
        buf[len] = '\n';
        len += 1;
        replaceLog(io, buf[0..len]) catch |err| {
            // An I/O error (only with --faults swarm): stop serving, as a careful server
            // must after a failed fsync. Nothing more is acknowledged.
            state.store_error = err;
            return;
        };
        a.done.set(io);
    }
}

fn replaceLog(io: Io, content: []const u8) !void {
    const cwd = Io.Dir.cwd();
    {
        const f = try cwd.createFile(io, "log.tmp", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, content);
        if (!buggy) try f.sync(io);
    }
    try cwd.rename("log.tmp", cwd, "log", io);
    if (!buggy) {
        // fsync the directory, so the rename itself is durable.
        const d = try cwd.openFile(io, ".", .{});
        defer d.close(io);
        try d.sync(io);
    }
}

fn client(io: Io, id: u8) !void {
    for (0..appends_per_client) |seq| {
        var rec_buf: [16]u8 = undefined;
        const rec = try std.fmt.bufPrint(&rec_buf, "c{d}-{d}", .{ id, seq });
        var done: Io.Event = .unset;
        try state.queue.putOne(io, .{ .record = rec, .done = &done });
        try done.wait(io);
        state.acked[id] = @intCast(seq + 1);
        var r: [1]u8 = undefined;
        io.random(&r);
        try io.sleep(.fromMicroseconds(r[0]), .awake);
    }
}

/// Runs after the restart. Reads are retried until two agree, so that a transient bit
/// flip (`--faults swarm`) is not mistaken for a corrupt log.
fn check(io: Io) !void {
    defer state.checked = true;
    var a: [max_log]u8 = undefined;
    var b: [max_log]u8 = undefined;
    var text = try readLog(io, &a);
    for (0..8) |_| {
        const again = try readLog(io, &b);
        if (std.mem.eql(u8, text, again)) break;
        @memcpy(a[0..again.len], again);
        text = a[0..again.len];
    } else return error.UnstableReads;

    if (text.len > 0 and text[text.len - 1] != '\n') return error.TornRecord;
    var next: [clients]u32 = @splat(0);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const c, const seq = parseRecord(line) orelse return error.TornRecord;
        if (seq != next[c]) return error.RecordsOutOfOrder;
        next[c] += 1;
    }
    state.recovered = 0;
    for (next, state.acked) |n, acked| {
        if (n < acked) return error.AckedRecordLost;
        state.recovered += n;
    }
}

fn readLog(io: Io, buf: []u8) ![]u8 {
    for (0..8) |_| {
        return Io.Dir.cwd().readFile(io, "log", buf) catch |err| switch (err) {
            error.FileNotFound => return buf[0..0],
            error.InputOutput => continue,
            else => |e| return e,
        };
    }
    return error.InputOutput;
}

fn parseRecord(line: []const u8) ?struct { usize, u32 } {
    if (line.len < 4 or line[0] != 'c') return null;
    const dash = std.mem.findScalar(u8, line, '-') orelse return null;
    const c = std.fmt.parseInt(usize, line[1..dash], 10) catch return null;
    const seq = std.fmt.parseInt(u32, line[dash + 1 ..], 10) catch return null;
    if (c >= clients) return null;
    return .{ c, seq };
}

pub fn scenario(w: *norn.World) !void {
    state = .{};
    state.queue = .init(&state.queue_buf);
    const io = w.io("db");
    try w.spawn("db", store, .{io});
    for (0..clients) |i| try w.spawn("db", client, .{ io, @as(u8, @intCast(i)) });
    // Crash somewhere in the first 20ms, while appends are in flight.
    const crash_at: i64 = @intCast(500 + (w.seed() >> 17) % 19_500);
    try w.runFor(.fromMicroseconds(crash_at));
    try w.crash("db");
    try w.restart("db", check, .{io});
    try w.runFor(.fromSeconds(1));
    if (!state.checked) return error.CheckDidNotRun;
}

pub fn summary(out: *Io.Writer) Io.Writer.Error!void {
    var acked: u32 = 0;
    for (state.acked) |n| acked += n;
    try out.print("{d} records acknowledged before the crash, {d} in the log after restart", .{ acked, state.recovered });
    if (state.store_error) |err| try out.print(", store stopped on error.{t}", .{err});
}
