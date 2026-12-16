//! Run through norn's own test runner (`src/test_runner.zig`), as a consumer would: these
//! tests only pass if `std.log` from simulated code reaches its host instead of std's
//! runner, which would count the `.err` lines and fail the test.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const norn = @import("norn");

const orders_log = std.log.scoped(.orders);

fn server(io: Io, n: u32) !void {
    for (0..n) |i| {
        try io.sleep(.fromMilliseconds(10), .awake);
        orders_log.err("order {d} rejected: connection reset", .{i});
        std.log.info("tick {d}", .{i});
    }
}

fn scenario(w: *norn.World) !void {
    try w.spawn("srv", server, .{ w.io("srv"), 3 });
    try w.spawn("cl", server, .{ w.io("cl"), 2 });
    try w.runFor(.fromSeconds(1));
}

test "std.log in simulated code goes to its host, not the test runner" {
    var buf: [64 * 1024]u8 = undefined;
    var trace: Io.Writer = .fixed(&buf);
    const w = try norn.World.init(testing.allocator, .{ .hosts = &.{ "srv", "cl" }, .trace_out = &trace });
    defer w.deinit();
    try scenario(w);
    // std's default format, without colors.
    try testing.expectEqualStrings(
        "error(orders): order 0 rejected: connection reset\ninfo: tick 0\n" ++
            "error(orders): order 1 rejected: connection reset\ninfo: tick 1\n" ++
            "error(orders): order 2 rejected: connection reset\ninfo: tick 2\n",
        w.hosts[0].stderr.items,
    );
    try testing.expect(std.mem.indexOf(u8, trace.buffered(), " srv task=1 log err hash=0x") != null);
    try testing.expect(std.mem.indexOf(u8, trace.buffered(), " cl task=2 log info hash=0x") != null);

    // The report shows what each host logged.
    var rbuf: [64 * 1024]u8 = undefined;
    var report: Io.Writer = .fixed(&rbuf);
    try w.writeReport(&report);
    try testing.expect(std.mem.indexOf(u8, report.buffered(), "  stderr of cl:\n    | error(orders): order 0 rejected: connection reset\n") != null);
}

test "the report keeps the last lines of a long log" {
    const w = try norn.World.init(testing.allocator, .{ .hosts = &.{"srv"} });
    defer w.deinit();
    try w.spawn("srv", server, .{ w.io("srv"), 40 });
    try w.runFor(.fromSeconds(2));
    var rbuf: [64 * 1024]u8 = undefined;
    var report: Io.Writer = .fixed(&rbuf);
    try w.writeReport(&report);
    const text = report.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "  stderr of srv (last lines):\n    | error(orders): order 34 rejected: connection reset\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "    | info: tick 39\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "tick 33\n") == null);
}

test "logging is deterministic: 200 seeds, twice each" {
    const seeds: norn.Seeds = .{};
    for (0..200) |i| {
        var hashes: [2]u64 = undefined;
        for (&hashes) |*h| {
            const w = try norn.World.init(testing.allocator, .{ .seed = seeds.get(@intCast(i)), .hosts = &.{ "srv", "cl" } });
            defer w.deinit();
            try scenario(w);
            h.* = w.traceHash();
        }
        try testing.expectEqual(hashes[0], hashes[1]);
    }
}

test "outside a simulation, std.log behaves as with std's runner" {
    std.log.info("not in a world: printed only at the runner's log level", .{});
}
