//! M4 tests: `norn.run` seed selection, the full trace (`Config.trace_out`), the report.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const root = @import("root.zig");
const World = @import("World.zig");
const harness = @import("test_harness.zig");

/// A small scenario with scheduling, timers, disk and network, so the trace has every
/// common kind of event in it.
const Mixed = struct {
    fn server(io: Io) anyerror!void {
        const addr: Io.net.IpAddress = .{ .ip4 = .unspecified(80) };
        var srv = try addr.listen(io, .{});
        defer srv.deinit(io);
        const s = try srv.accept(io);
        defer s.close(io);
        var buf: [16]u8 = undefined;
        var vec = [_][]u8{&buf};
        const n = try s.read(io, &vec);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = "got", .data = buf[0..n] });
    }

    fn client(io: Io) anyerror!void {
        try io.sleep(.fromMilliseconds(1), .awake);
        const name = try Io.net.HostName.init("a");
        const s = try name.connect(io, 80, .{ .mode = .stream });
        defer s.close(io);
        var wbuf: [16]u8 = undefined;
        var w = s.writer(io, &wbuf);
        try w.interface.writeAll("hi");
        try w.interface.flush();
    }

    fn scenario(w: *World) !void {
        try w.spawn("a", server, .{w.io("a")});
        try w.spawn("b", client, .{w.io("b")});
        try w.runFor(.fromSeconds(1));
    }
};

const hosts: []const []const u8 = &.{ "a", "b" };

fn tracedRun(gpa: std.mem.Allocator, seed: u64, faults: World.Faults, text: *Io.Writer.Allocating) !u64 {
    const w = try World.init(gpa, .{ .seed = seed, .hosts = hosts, .faults = faults, .trace_out = &text.writer });
    defer w.deinit();
    try Mixed.scenario(w);
    return w.traceHash();
}

test "the full trace is deterministic and does not change the trace hash" {
    try harness.expectDeterministic(Mixed.scenario, hosts, harness.determinism_seeds, .must_vary);
    const seeds: root.Seeds = .{};
    for (0..harness.determinism_seeds) |i| {
        const s = seeds.get(@intCast(i));
        var a: Io.Writer.Allocating = .init(testing.allocator);
        defer a.deinit();
        var b: Io.Writer.Allocating = .init(testing.allocator);
        defer b.deinit();
        const ha = try tracedRun(testing.allocator, s, .swarm, &a);
        const hb = try tracedRun(testing.allocator, s, .swarm, &b);
        try testing.expectEqual(ha, hb);
        try testing.expectEqualStrings(a.written(), b.written());
        // Observing the run must not change it.
        try testing.expectEqual(ha, try harness.runOnce(Mixed.scenario, hosts, s, .swarm));
    }
}

test "trace lines name hosts and decode events" {
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    _ = try tracedRun(testing.allocator, 1, .none, &text);
    const t = text.written();
    for ([_][]const u8{
        " a task=1 spawn root\n",
        " b task=2 block on sleep\n",
        " b task=4 net lookup\n", // HostName.connect looks up in a task of its own
        " a task=1 net listen port=80\n",
        " net accept conn=1\n",
        " b task=2 net write conn=1 bytes=2\n",
        " a net deliver conn=1 bytes=2\n",
        " a task=1 net read conn=1 bytes=2\n",
        " a task=1 disk create ino=",
        " - clock\n",
    }) |want| {
        if (std.mem.find(u8, t, want) == null) {
            std.debug.print("missing \"{s}\" in trace:\n{s}\n", .{ want, t });
            return error.TestExpectedEqual;
        }
    }
}

test "the report shows the swarm fault mix, down hosts and decoded events" {
    const w = try World.init(testing.allocator, .{ .seed = 3, .hosts = hosts, .faults = .swarm });
    defer w.deinit();
    try Mixed.scenario(w);
    try w.crash("a");
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try w.writeReport(&out.writer);
    const r = out.written();
    try testing.expect(std.mem.find(u8, r, "  swarm faults:") != null);
    try testing.expect(std.mem.find(u8, r, "  host a is down (crashed)\n") != null);
    try testing.expect(std.mem.find(u8, r, " a crash\n") != null);
    try testing.expect(std.mem.find(u8, r, "last ") != null);
}

// ---------------------------------------------------------------------------------------

const Count = struct {
    var runs: u32 = 0;
    var last_seed: u64 = 0;
    fn scenario(w: *World) !void {
        runs += 1;
        last_seed = w.seed();
    }
};

fn environ(entries: [:null]const ?[*:0]const u8) ?std.process.Environ {
    if (std.process.Environ.Block != std.process.Environ.PosixBlock) return null;
    return .{ .block = .{ .slice = entries } };
}

test "run takes NORN_SEED from the environment it is given" {
    const with = environ(&.{ "HOME=/x", "NORN_SEED=0x1234" }) orelse return error.SkipZigTest;
    const without = environ(&.{"HOME=/x"}).?;

    Count.runs = 0;
    try root.run(.{ .gpa = testing.allocator, .seeds = .{ .count = 5 }, .hosts = hosts, .environ = without }, Count.scenario);
    try testing.expectEqual(5, Count.runs);

    Count.runs = 0;
    try root.run(.{ .gpa = testing.allocator, .seeds = .{ .count = 5 }, .hosts = hosts, .environ = with }, Count.scenario);
    try testing.expectEqual(1, Count.runs);
    try testing.expectEqual(0x1234, Count.last_seed);

    for ([_][:null]const ?[*:0]const u8{ &.{"NORN_SEED=banana"}, &.{"NORN_SEED=0"} }) |bad| {
        try testing.expectError(error.InvalidNornSeed, root.run(.{
            .gpa = testing.allocator,
            .hosts = hosts,
            .environ = environ(bad).?,
        }, Count.scenario));
    }
}
