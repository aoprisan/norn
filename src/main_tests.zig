//! `spawnMain`: unchanged `main` functions as processes on simulated hosts. Every form
//! start.zig accepts, args and environment, exit codes in the trace, and what a process
//! leaves behind when it ends (nothing: tasks, handles and memory go with it).

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const testing = std.testing;
const World = @import("World.zig");
const harness = @import("test_harness.zig");

const one_host: []const []const u8 = &.{"a"};
const two_hosts: []const []const u8 = &.{ "a", "b" };

fn hostOut(w: *World, host: []const u8) []const u8 {
    for (w.hosts) |*h| if (std.mem.eql(u8, h.name, host)) return h.stdout.items;
    unreachable;
}

fn hostErr(w: *World, host: []const u8) []const u8 {
    for (w.hosts) |*h| if (std.mem.eql(u8, h.name, host)) return h.stderr.items;
    unreachable;
}

fn print(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    var fw = Io.File.stdout().writer(io, &buf);
    try fw.interface.print(fmt, args);
    try fw.interface.flush();
}

// ---------------------------------------------------------------------------------------
// Every main form

const Forms = struct {
    var ran: u32 = 0;

    fn bare() void {
        ran += 1;
    }

    fn minimalU8(init: std.process.Init.Minimal) u8 {
        // Args and environment through the raw vector and block, without an allocator.
        var it = init.args.iterate();
        _ = it.skip();
        const arg = it.next().?;
        const v = init.environ.getPosix("CODE").?;
        const a = std.fmt.parseInt(u8, arg, 10) catch 255;
        const b = std.fmt.parseInt(u8, v, 10) catch 255;
        return a +| b;
    }

    fn juicyVoid(init: std.process.Init) !void {
        const io = init.io;
        const args = try init.minimal.args.toSlice(init.arena.allocator());
        const t0 = Io.Clock.awake.now(io);
        try io.sleep(.fromSeconds(5), .awake);
        try print(io, "{s} {s}: slept {f}, GREETING={s}\n", .{
            args[0],
            args[1],
            t0.durationTo(Io.Clock.awake.now(io)),
            init.environ_map.get("GREETING").?,
        });
    }

    fn juicyU8(init: std.process.Init) !u8 {
        // Leaked on purpose: a leak report, then the memory goes with the process.
        _ = try init.gpa.alloc(u8, 100);
        _ = try init.arena.allocator().alloc(u8, 1000);
        if (init.environ_map.get("FAIL") != null) return error.Boom;
        return 7;
    }

    fn forever(init: std.process.Init) noreturn {
        while (true) init.io.sleep(.fromSeconds(1), .awake) catch {};
    }
};

test "spawnMain runs every main form start.zig accepts" {
    const w = try World.init(testing.allocator, .{ .hosts = &.{ "a", "b", "c", "d", "e" } });
    defer w.deinit();
    Forms.ran = 0;
    try w.spawnMain("a", Forms.bare, .{});
    try w.spawnMain("b", Forms.minimalU8, .{ .args = &.{ "prog", "40" }, .env = &.{.{ .name = "CODE", .value = "2" }} });
    try w.spawnMain("c", Forms.juicyVoid, .{
        .args = &.{ "app", "--flag" },
        .env = &.{.{ .name = "GREETING", .value = "hi" }},
    });
    try w.spawnMain("d", Forms.juicyU8, .{ .on_leak = .ignore });
    try w.spawnMain("e", Forms.forever, .{});
    try w.runFor(.fromSeconds(10));
    try testing.expectEqual(1, Forms.ran);
    try testing.expectEqual(0, w.exitCode("a"));
    try testing.expectEqual(42, w.exitCode("b"));
    try testing.expectEqual(0, w.exitCode("c"));
    try testing.expectEqualStrings("app --flag: slept 5s, GREETING=hi\n", hostOut(w, "c"));
    try testing.expectEqual(7, w.exitCode("d"));
    try testing.expectEqual(null, w.exitCode("e"));
    // The never-returning main is still running; deinit frees its process.
}

test "spawnMain with no args passes the host name as argv[0]" {
    const S = struct {
        fn main(init: std.process.Init) !void {
            const args = try init.minimal.args.toSlice(init.arena.allocator());
            try testing.expectEqual(1, args.len);
            try print(init.io, "{s} env={d}\n", .{ args[0], init.environ_map.count() });
        }
    };
    const w = try World.init(testing.allocator, .{ .hosts = two_hosts });
    defer w.deinit();
    try w.spawnMain("b", S.main, .{});
    try w.runFor(.fromSeconds(1));
    try testing.expectEqualStrings("b env=0\n", hostOut(w, "b"));
}

test "an error from main fails the run, or exits 1 with on_error = .exit" {
    const fail_env: []const World.MainOptions.EnvVar = &.{.{ .name = "FAIL", .value = "1" }};
    {
        const w = try World.init(testing.allocator, .{ .hosts = one_host });
        defer w.deinit();
        try w.spawnMain("a", Forms.juicyU8, .{ .env = fail_env });
        try testing.expectError(error.TaskFailed, w.runFor(.fromSeconds(1)));
        try testing.expectEqualStrings("Boom", w.failure.?.err);
    }
    {
        const w = try World.init(testing.allocator, .{ .hosts = one_host });
        defer w.deinit();
        try w.spawnMain("a", Forms.juicyU8, .{ .env = fail_env, .on_error = .exit, .on_leak = .ignore });
        try w.runFor(.fromSeconds(1));
        try testing.expectEqual(1, w.exitCode("a"));
        try testing.expectEqualStrings("error: Boom\n", hostErr(w, "a"));
    }
}

test "the exit code is in the trace" {
    var buf: [64 * 1024]u8 = undefined;
    var out: Io.Writer = .fixed(&buf);
    const w = try World.init(testing.allocator, .{ .hosts = two_hosts, .trace_out = &out });
    defer w.deinit();
    try w.spawnMain("b", Forms.minimalU8, .{ .args = &.{ "p", "3" }, .env = &.{.{ .name = "CODE", .value = "0" }} });
    try w.runFor(.fromSeconds(1));
    try testing.expect(std.mem.indexOf(u8, out.buffered(), " b task=1 exit code=3\n") != null);
}

test "memory left in init.gpa when main returns is a leak; the arena is not" {
    const S = struct {
        fn tidy(init: std.process.Init) !void {
            // Arena memory and the environment map are freed by norn, never leaks.
            _ = try init.arena.allocator().alloc(u8, 4096);
            try init.environ_map.put("ADDED", "by main");
            const x = try init.gpa.alloc(u8, 10);
            init.gpa.free(x);
        }
    };
    {
        const w = try World.init(testing.allocator, .{ .hosts = one_host });
        defer w.deinit();
        try w.spawnMain("a", S.tidy, .{});
        try w.runFor(.fromSeconds(1));
        try testing.expectEqual(0, w.exitCode("a"));
    }
    {
        // Default: the run fails, and the report says how much.
        const w = try World.init(testing.allocator, .{ .hosts = one_host });
        defer w.deinit();
        try w.spawnMain("a", Forms.juicyU8, .{});
        try testing.expectError(error.TaskFailed, w.runFor(.fromSeconds(1)));
        try testing.expectEqualStrings("MemoryLeak", w.failure.?.err);
        var buf: [16 * 1024]u8 = undefined;
        var out: Io.Writer = .fixed(&buf);
        try w.writeReport(&out);
        try testing.expect(std.mem.indexOf(u8, out.buffered(), "main on a leaked 1 allocation(s), 100 bytes\n") != null);
    }
    {
        // .ignore: only the trace has it.
        var buf: [64 * 1024]u8 = undefined;
        var out: Io.Writer = .fixed(&buf);
        const w = try World.init(testing.allocator, .{ .hosts = one_host, .trace_out = &out });
        defer w.deinit();
        try w.spawnMain("a", Forms.juicyU8, .{ .on_leak = .ignore });
        try w.runFor(.fromSeconds(1));
        try testing.expectEqual(7, w.exitCode("a"));
        try testing.expect(std.mem.indexOf(u8, out.buffered(), " leak allocations=1 bytes=100\n") != null);
    }
}

// ---------------------------------------------------------------------------------------
// Process lifetime

const port = 8080;

/// A server whose `main` returns while its accept loop, an open connection and a
/// background task are still running. All of them must go with it.
const Server = struct {
    fn serveConn(io: Io, s: net.Stream) !void {
        var buf: [16]u8 = undefined;
        var vec = [_][]u8{&buf};
        while (true) {
            const n = s.read(io, &vec) catch return;
            if (n == 0) return;
        }
    }

    fn acceptLoop(io: Io, server: *net.Server) !void {
        while (true) {
            const s = try server.accept(io);
            _ = try io.concurrent(serveConn, .{ io, s });
        }
    }

    fn ticker(io: Io) void {
        while (true) io.sleep(.fromMilliseconds(100), .awake) catch return;
    }

    fn main(init: std.process.Init) !u8 {
        const io = init.io;
        const addr: net.IpAddress = .{ .ip4 = .unspecified(port) };
        var server = try addr.listen(io, .{});
        _ = try io.concurrent(acceptLoop, .{ io, &server });
        _ = try io.concurrent(ticker, .{io});
        const name = init.environ_map.get("LIFETIME_MS") orelse "500";
        try io.sleep(.fromMilliseconds(try std.fmt.parseInt(i64, name, 10)), .awake);
        // Returns without closing anything, like a real program calling exit.
        return 3;
    }
};

const Client = struct {
    var connected: bool = false;
    var after_exit: ?anyerror = null;

    fn main(io: Io) !void {
        const name = try net.HostName.init("a");
        const s = try name.connect(io, port, .{ .mode = .stream });
        connected = true;
        var buf: [16]u8 = undefined;
        var vec = [_][]u8{&buf};
        // The server process exits: its end of the connection closes.
        const n = s.read(io, &vec) catch |err| switch (err) {
            error.ConnectionResetByPeer => 0,
            else => return err,
        };
        try testing.expectEqual(0, n);
        s.close(io);
        // The listener is gone too.
        if (name.connect(io, port, .{ .mode = .stream })) |again| {
            again.close(io);
        } else |err| after_exit = err;
    }
};

fn lifetimeScenario(w: *World) !void {
    Client.connected = false;
    Client.after_exit = null;
    try w.spawnMain("a", Server.main, .{});
    try w.spawn("b", Client.main, .{w.io("b")});
    try w.runFor(.fromSeconds(30));
    try testing.expect(Client.connected);
    try testing.expectEqual(error.ConnectionRefused, Client.after_exit.?);
    try testing.expectEqual(3, w.exitCode("a"));
    // Only the scenario's client task could be left, and it finished.
    try testing.expectEqual(0, w.live.items.len);
}

test "when main returns, its tasks stop and its sockets close" {
    const w = try World.init(testing.allocator, .{ .hosts = two_hosts });
    defer w.deinit();
    try lifetimeScenario(w);
    for (w.hosts[0].fds.items) |x| try testing.expectEqual(null, x);
}

test "spawnMain: one main per host, crash and restartMain" {
    const w = try World.init(testing.allocator, .{ .hosts = two_hosts });
    defer w.deinit();
    try w.spawnMain("a", Server.main, .{ .env = &.{.{ .name = "LIFETIME_MS", .value = "10000" }} });
    try testing.expectError(error.MainRunning, w.spawnMain("a", Forms.bare, .{}));
    try testing.expectError(error.UnknownHost, w.spawnMain("zz", Forms.bare, .{}));
    try w.runFor(.fromSeconds(1));
    try w.crash("a");
    try testing.expectEqual(null, w.exitCode("a"));
    try testing.expectError(error.HostDown, w.spawnMain("a", Forms.bare, .{}));
    try w.restartMain("a", Server.main, .{});
    try testing.expectError(error.HostUp, w.restartMain("a", Server.main, .{}));
    try w.runFor(.fromSeconds(1));
    try testing.expectEqual(3, w.exitCode("a"));
    // The host is free for the next process.
    try w.spawnMain("a", Forms.bare, .{});
    try w.runFor(.fromSeconds(1));
    try testing.expectEqual(0, w.exitCode("a"));
}

test "spawnMain is deterministic" {
    try harness.expectDeterministic(lifetimeScenario, two_hosts, harness.determinism_seeds, .must_vary);
}
