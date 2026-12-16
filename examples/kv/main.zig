//! The kv store, run for real: three nodes on this machine, over real TCP and a real
//! disk. This is the same code norn's demo tests, started the ordinary 0.17 way.
//!
//!   zig build kv -- serve 0        (and 1, 2, in other terminals)
//!   zig build kv -- put 3 42
//!   zig build kv -- get 3

const std = @import("std");
const Io = std.Io;
const kv = @import("kv");

const nodes = [_]kv.Node{
    .{ .host = "127.0.0.1", .peer_port = 7100, .client_port = 7101 },
    .{ .host = "127.0.0.1", .peer_port = 7102, .client_port = 7103 },
    .{ .host = "127.0.0.1", .peer_port = 7104, .client_port = 7105 },
};

const usage =
    \\usage: kv serve ID       run node ID (0, 1 or 2); state goes to kv-data/ID
    \\       kv put KEY VALUE  KEY is 0..15, VALUE a number
    \\       kv get KEY
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out_buf: [256]u8 = undefined;
    var fw = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &fw.interface;
    defer out.flush() catch {};

    if (args.len == 3 and std.mem.eql(u8, args[1], "serve")) {
        const id = std.fmt.parseInt(u8, args[2], 10) catch return bad(out);
        if (id >= nodes.len) return bad(out);
        var path_buf: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "kv-data/{d}", .{id});
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, path);
        const dir = try cwd.openDir(io, path, .{});
        defer dir.close(io);
        try out.print("node {d}: peers on port {d}, clients on port {d}, state in {s}\n", .{
            id, nodes[id].peer_port, nodes[id].client_port, path,
        });
        try out.flush();
        try kv.serve(io, init.gpa, .{ .nodes = &nodes, .self = id, .dir = dir });
        return 0;
    }

    // A command-line client: a fresh id, and a sequence number that grows across runs,
    // so the store's duplicate detection never mistakes a new put for a resend.
    var r: [1]u8 = undefined;
    io.random(&r);
    var c: kv.Client = .init(io, &nodes, 4 + r[0] % (kv.max_clients - 4));
    defer c.deinit();
    c.seq = @intCast(@divTrunc(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));

    if (args.len == 4 and std.mem.eql(u8, args[1], "put")) {
        const key = std.fmt.parseInt(u32, args[2], 10) catch return bad(out);
        const value = std.fmt.parseInt(u64, args[3], 10) catch return bad(out);
        if (key >= kv.max_keys) return bad(out);
        try c.put(key, value);
        try out.writeAll("ok\n");
        return 0;
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "get")) {
        const key = std.fmt.parseInt(u32, args[2], 10) catch return bad(out);
        if (key >= kv.max_keys) return bad(out);
        try out.print("{d}\n", .{try c.get(key)});
        return 0;
    }
    return bad(out);
}

fn bad(out: *Io.Writer) !u8 {
    try out.writeAll(usage);
    return 2;
}
