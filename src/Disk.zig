//! One host's filesystem: an in-memory tree with a crash model. No scheduling here; the
//! `std.Io` ops in `World.zig` call into it.
//!
//! Every node has a current state (what the program sees, like the page cache) and a
//! durable state (what a crash keeps for sure). Each change is applied to the current state
//! and appended to the node's pending log. `fsync` on a file replays its log into its
//! durable data; `fsync` on a directory does the same for its entries. On `crash`, every
//! node keeps its durable state plus a random prefix of its log, and the last write of
//! that prefix may be torn at a sector boundary.
//!
//! The logs are per node, which gives these rules, all checked by tests:
//! - A file's data and its directory entry are separate: fsync the file *and* the
//!   directory, or a crash may keep one without the other.
//! - A rename inside one directory is atomic under crash. A rename between two
//!   directories is two log entries and may survive as either half.
//! - Writes to one file persist in order (prefix), never with holes.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Prng = @import("Prng.zig");

const Disk = @This();

pub const sector_size = 512;
pub const max_name_bytes = 255;
pub const max_path_bytes = 4096;

gpa: Allocator,
/// Every node not yet freed, in creation order, so crash replay order is deterministic.
nodes: std.ArrayList(*Node) = .empty,
next_ino: u64 = 1,
root: *Node,

pub const Kind = enum { file, dir };

pub const Node = struct {
    ino: u64,
    kind: Kind,
    permissions: Io.File.Permissions,
    atime: i96,
    mtime: i96,
    ctime: i96,
    /// Entries naming this node, in the current state.
    nlink: u32 = 0,
    /// The directory holding this one, for `..` (directories only).
    parent: ?*Node = null,

    data: std.ArrayList(u8) = .empty,
    durable_data: std.ArrayList(u8) = .empty,
    pending: std.ArrayList(FileOp) = .empty,

    /// Sorted by name, so listing order never depends on insertion history.
    entries: std.ArrayList(Entry) = .empty,
    durable_entries: std.ArrayList(Entry) = .empty,
    dir_log: std.ArrayList(DirOp) = .empty,

    /// flock state. `lock_word` is a futex word, bumped on every release.
    lock_shared: u32 = 0,
    lock_exclusive: bool = false,
    lock_word: u32 = 0,

    mark: bool = false,
};

pub const Entry = struct {
    name: []u8,
    node: *Node,
};

const FileOp = union(enum) {
    write: struct { offset: u64, bytes: []u8 },
    set_length: u64,
};

const DirOp = union(enum) {
    add: Entry,
    remove: []u8,
    rename: struct { from: []u8, to: []u8 },
};

pub fn init(gpa: Allocator, now: i96) Disk {
    var d: Disk = .{ .gpa = gpa, .root = undefined };
    d.root = d.newNode(.dir, .default_dir, now);
    d.root.nlink = 1;
    return d;
}

pub fn deinit(d: *Disk) void {
    for (d.nodes.items) |n| d.freeNode(n);
    d.nodes.deinit(d.gpa);
}

pub fn newNode(d: *Disk, kind: Kind, permissions: Io.File.Permissions, now: i96) *Node {
    const n = d.gpa.create(Node) catch oom();
    n.* = .{ .ino = d.next_ino, .kind = kind, .permissions = permissions, .atime = now, .mtime = now, .ctime = now };
    d.next_ino += 1;
    d.nodes.append(d.gpa, n) catch oom();
    return n;
}

fn freeNode(d: *Disk, n: *Node) void {
    const gpa = d.gpa;
    n.data.deinit(gpa);
    n.durable_data.deinit(gpa);
    clearFileLog(gpa, n);
    n.pending.deinit(gpa);
    clearEntries(gpa, &n.entries);
    n.entries.deinit(gpa);
    clearEntries(gpa, &n.durable_entries);
    n.durable_entries.deinit(gpa);
    clearDirLog(gpa, n);
    n.dir_log.deinit(gpa);
    gpa.destroy(n);
}

// ---------------------------------------------------------------------------------------
// Paths
// ---------------------------------------------------------------------------------------

pub const LookupError = error{ FileNotFound, NotDir, NameTooLong, BadPathName };

/// A path split into the directory holding its last component, and that component.
pub const Parent = struct {
    dir: *Node,
    /// May be "." or "..".
    name: []const u8,
    trailing_slash: bool,

    pub fn isDot(p: Parent) bool {
        return std.mem.eql(u8, p.name, ".") or std.mem.eql(u8, p.name, "..");
    }
};

/// Resolves every component of `path` but the last, starting at `start` (or the root for
/// an absolute path). There are no symlinks.
pub fn resolveParent(d: *Disk, start: *Node, path: []const u8) LookupError!Parent {
    if (path.len == 0) return error.FileNotFound;
    if (path.len >= max_path_bytes) return error.NameTooLong;
    if (std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
    var cur = if (path[0] == '/') d.root else start;
    if (cur.kind != .dir) return error.NotDir;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return .{ .dir = d.root, .name = ".", .trailing_slash = true };
    const slash = std.mem.findScalarLast(u8, trimmed, '/');
    const prefix = if (slash) |i| trimmed[0..i] else "";
    const name = if (slash) |i| trimmed[i + 1 ..] else trimmed;
    var it = std.mem.tokenizeScalar(u8, prefix, '/');
    while (it.next()) |c| {
        const next = try d.step(cur, c);
        if (next.kind != .dir) return error.NotDir;
        cur = next;
    }
    if (name.len > max_name_bytes) return error.NameTooLong;
    return .{ .dir = cur, .name = name, .trailing_slash = trimmed.len != path.len };
}

fn step(d: *Disk, dir: *Node, name: []const u8) LookupError!*Node {
    if (name.len > max_name_bytes) return error.NameTooLong;
    if (std.mem.eql(u8, name, ".")) return dir;
    if (std.mem.eql(u8, name, "..")) return dir.parent orelse d.root;
    return find(dir, name) orelse error.FileNotFound;
}

/// The node a resolved path names.
pub fn child(d: *Disk, p: Parent) LookupError!*Node {
    const n = try d.step(p.dir, p.name);
    if (p.trailing_slash and n.kind != .dir) return error.NotDir;
    return n;
}

pub fn lookup(d: *Disk, start: *Node, path: []const u8) LookupError!*Node {
    return d.child(try d.resolveParent(start, path));
}

pub fn find(dir: *const Node, name: []const u8) ?*Node {
    const i = indexOf(dir.entries.items, name) orelse return null;
    return dir.entries.items[i].node;
}

/// True if `n` is `dir` or below it. Moving a directory there would create a cycle.
pub fn isWithin(n: *const Node, dir: *const Node) bool {
    var cur: ?*const Node = n;
    while (cur) |c| : (cur = c.parent) if (c == dir) return true;
    return false;
}

/// The absolute path of a directory. `buf` must hold `max_path_bytes`.
pub fn dirPath(d: *Disk, dir: *const Node, buf: []u8) error{NameTooLong}![]const u8 {
    var end = buf.len;
    var cur = dir;
    while (cur != d.root) {
        const parent = cur.parent orelse break;
        const name = for (parent.entries.items) |e| {
            if (e.node == cur) break e.name;
        } else break; // unlinked; report what is left
        if (end < name.len + 1) return error.NameTooLong;
        end -= name.len;
        @memcpy(buf[end..][0..name.len], name);
        end -= 1;
        buf[end] = '/';
        cur = parent;
    }
    if (end == buf.len) {
        if (end == 0) return error.NameTooLong;
        end -= 1;
        buf[end] = '/';
    }
    return buf[end..];
}

// ---------------------------------------------------------------------------------------
// Changes. Each one updates the current state and appends to a pending log.
// ---------------------------------------------------------------------------------------

/// Adds `name` to `dir`, replacing an entry of the same name.
pub fn link(d: *Disk, dir: *Node, name: []const u8, node: *Node, now: i96) void {
    assert(dir.kind == .dir);
    if (putEntry(d.gpa, &dir.entries, d.dupe(name), node)) |old| old.nlink -= 1;
    node.nlink += 1;
    if (node.kind == .dir) node.parent = dir;
    dir.dir_log.append(d.gpa, .{ .add = .{ .name = d.dupe(name), .node = node } }) catch oom();
    dir.mtime = now;
    dir.ctime = now;
}

pub fn unlink(d: *Disk, dir: *Node, name: []const u8, now: i96) void {
    const i = indexOf(dir.entries.items, name).?;
    const e = dir.entries.orderedRemove(i);
    e.node.nlink -= 1;
    e.node.ctime = now;
    d.gpa.free(e.name);
    dir.dir_log.append(d.gpa, .{ .remove = d.dupe(name) }) catch oom();
    dir.mtime = now;
    dir.ctime = now;
}

/// Moves an entry, replacing the target. The caller has checked the POSIX rules.
pub fn rename(d: *Disk, old_dir: *Node, old_name: []const u8, new_dir: *Node, new_name: []const u8, now: i96) void {
    const node = find(old_dir, old_name).?;
    if (old_dir != new_dir) {
        d.unlink(old_dir, old_name, now);
        d.link(new_dir, new_name, node, now);
        return;
    }
    const i = indexOf(old_dir.entries.items, old_name).?;
    d.gpa.free(old_dir.entries.orderedRemove(i).name);
    if (putEntry(d.gpa, &old_dir.entries, d.dupe(new_name), node)) |old| old.nlink -= 1;
    // One log entry, so the rename is atomic under crash.
    old_dir.dir_log.append(d.gpa, .{ .rename = .{ .from = d.dupe(old_name), .to = d.dupe(new_name) } }) catch oom();
    old_dir.mtime = now;
    old_dir.ctime = now;
    node.ctime = now;
}

pub fn write(d: *Disk, node: *Node, offset: u64, bytes: []const u8, now: i96) void {
    assert(node.kind == .file);
    if (bytes.len == 0) return;
    applyWrite(d.gpa, &node.data, offset, bytes);
    node.pending.append(d.gpa, .{ .write = .{ .offset = offset, .bytes = d.dupe(bytes) } }) catch oom();
    node.mtime = now;
    node.ctime = now;
}

pub fn setLength(d: *Disk, node: *Node, len: u64, now: i96) void {
    assert(node.kind == .file);
    applySetLength(d.gpa, &node.data, len);
    node.pending.append(d.gpa, .{ .set_length = len }) catch oom();
    node.mtime = now;
    node.ctime = now;
}

/// fsync: everything pending on `node` becomes durable.
pub fn sync(d: *Disk, node: *Node) void {
    switch (node.kind) {
        .file => {
            for (node.pending.items) |op| applyFileOp(d.gpa, &node.durable_data, op, null);
            clearFileLog(d.gpa, node);
        },
        .dir => {
            for (node.dir_log.items) |op| applyDirOp(d.gpa, &node.durable_entries, op);
            clearDirLog(d.gpa, node);
        },
    }
}

/// A failed fsync. As on Linux, the pending changes stay visible but will never reach
/// the disk: a later successful fsync does not write them, and a crash drops them.
pub fn dropPending(d: *Disk, node: *Node) void {
    switch (node.kind) {
        .file => clearFileLog(d.gpa, node),
        .dir => clearDirLog(d.gpa, node),
    }
}

// ---------------------------------------------------------------------------------------
// Crash
// ---------------------------------------------------------------------------------------

/// Power loss. Each node keeps its durable state plus a random prefix of its pending log;
/// the last write kept may be torn at a sector boundary. Then nodes no longer reachable
/// from the root are freed, as fsck would. Callers must have closed every handle.
pub fn crash(d: *Disk, prng: *Prng) void {
    const gpa = d.gpa;
    for (d.nodes.items) |n| {
        switch (n.kind) {
            .file => {
                const keep = prng.below(n.pending.items.len + 1);
                for (n.pending.items[0..keep], 0..) |op, i| {
                    const tear = i + 1 == keep and prng.chance(1, 2);
                    applyFileOp(gpa, &n.durable_data, op, if (tear) prng else null);
                }
                clearFileLog(gpa, n);
                n.data.clearRetainingCapacity();
                n.data.appendSlice(gpa, n.durable_data.items) catch oom();
            },
            .dir => {
                const keep = prng.below(n.dir_log.items.len + 1);
                for (n.dir_log.items[0..keep]) |op| applyDirOp(gpa, &n.durable_entries, op);
                clearDirLog(gpa, n);
                copyEntries(gpa, &n.entries, n.durable_entries.items);
            },
        }
        n.lock_shared = 0;
        n.lock_exclusive = false;
        n.lock_word +%= 1;
    }
    d.collect();
}

/// Recomputes parents and link counts from the root and frees unreachable nodes. Since
/// directory logs are independent, a crash can leave one directory named twice (a
/// half-kept move); the second name found is dropped.
fn collect(d: *Disk) void {
    const gpa = d.gpa;
    for (d.nodes.items) |n| {
        n.mark = false;
        n.nlink = 0;
    }
    d.root.mark = true;
    d.root.parent = null;
    d.root.nlink = 1;
    var queue: std.ArrayList(*Node) = .empty;
    defer queue.deinit(gpa);
    queue.append(gpa, d.root) catch oom();
    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const dir = queue.items[qi];
        var i: usize = 0;
        while (i < dir.entries.items.len) {
            const n = dir.entries.items[i].node;
            if (n.kind == .dir and n.mark) {
                const name = dir.entries.items[i].name;
                if (indexOf(dir.durable_entries.items, name)) |j|
                    gpa.free(dir.durable_entries.orderedRemove(j).name);
                gpa.free(dir.entries.orderedRemove(i).name);
                continue;
            }
            if (n.kind == .dir) {
                n.parent = dir;
                queue.append(gpa, n) catch oom();
            }
            n.mark = true;
            n.nlink += 1;
            i += 1;
        }
    }
    var kept: usize = 0;
    for (d.nodes.items) |n| {
        if (n.mark) {
            d.nodes.items[kept] = n;
            kept += 1;
        } else d.freeNode(n);
    }
    d.nodes.shrinkRetainingCapacity(kept);
}

// ---------------------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------------------

fn applyWrite(gpa: Allocator, list: *std.ArrayList(u8), offset: u64, bytes: []const u8) void {
    const off: usize = @intCast(offset);
    const end = off + bytes.len;
    if (end > list.items.len) list.appendNTimes(gpa, 0, end - list.items.len) catch oom();
    @memcpy(list.items[off..end], bytes);
}

fn applySetLength(gpa: Allocator, list: *std.ArrayList(u8), len: u64) void {
    const n: usize = @intCast(len);
    if (n <= list.items.len)
        list.shrinkRetainingCapacity(n)
    else
        list.appendNTimes(gpa, 0, n - list.items.len) catch oom();
}

/// With `tear`, only a prefix of a write survives, cut at an absolute sector boundary
/// (possibly before its first byte).
fn applyFileOp(gpa: Allocator, list: *std.ArrayList(u8), op: FileOp, tear: ?*Prng) void {
    switch (op) {
        .set_length => |len| applySetLength(gpa, list, len),
        .write => |w| {
            var bytes = w.bytes;
            if (tear) |prng| {
                const end = w.offset + bytes.len;
                const first = std.mem.alignForward(u64, w.offset + 1, sector_size);
                const boundaries = if (first < end) (end - 1 - first) / sector_size + 1 else 0;
                const pick = prng.below(boundaries + 1);
                const cut = if (pick == 0) w.offset else first + (pick - 1) * sector_size;
                bytes = bytes[0..@intCast(cut - w.offset)];
            }
            if (bytes.len > 0) applyWrite(gpa, list, w.offset, bytes);
        },
    }
}

fn applyDirOp(gpa: Allocator, list: *std.ArrayList(Entry), op: DirOp) void {
    switch (op) {
        .add => |e| _ = putEntry(gpa, list, gpa.dupe(u8, e.name) catch oom(), e.node),
        .remove => |name| if (indexOf(list.items, name)) |i| gpa.free(list.orderedRemove(i).name),
        .rename => |r| if (indexOf(list.items, r.from)) |i| {
            const e = list.orderedRemove(i);
            gpa.free(e.name);
            _ = putEntry(gpa, list, gpa.dupe(u8, r.to) catch oom(), e.node);
        },
    }
}

/// Inserts an entry (taking ownership of `name`) in sorted position. Returns the node it
/// replaced, if any.
fn putEntry(gpa: Allocator, list: *std.ArrayList(Entry), name: []u8, node: *Node) ?*Node {
    for (list.items, 0..) |*e, i| switch (std.mem.order(u8, e.name, name)) {
        .lt => {},
        .eq => {
            gpa.free(name);
            const old = e.node;
            e.node = node;
            return old;
        },
        .gt => {
            list.insert(gpa, i, .{ .name = name, .node = node }) catch oom();
            return null;
        },
    };
    list.append(gpa, .{ .name = name, .node = node }) catch oom();
    return null;
}

fn indexOf(entries: []const Entry, name: []const u8) ?usize {
    for (entries, 0..) |e, i| if (std.mem.eql(u8, e.name, name)) return i;
    return null;
}

fn copyEntries(gpa: Allocator, dst: *std.ArrayList(Entry), src: []const Entry) void {
    clearEntries(gpa, dst);
    for (src) |e| dst.append(gpa, .{ .name = gpa.dupe(u8, e.name) catch oom(), .node = e.node }) catch oom();
}

fn clearEntries(gpa: Allocator, list: *std.ArrayList(Entry)) void {
    for (list.items) |e| gpa.free(e.name);
    list.clearRetainingCapacity();
}

fn clearFileLog(gpa: Allocator, n: *Node) void {
    for (n.pending.items) |op| switch (op) {
        .write => |w| gpa.free(w.bytes),
        .set_length => {},
    };
    n.pending.clearRetainingCapacity();
}

fn clearDirLog(gpa: Allocator, n: *Node) void {
    for (n.dir_log.items) |op| switch (op) {
        .add => |e| gpa.free(e.name),
        .remove => |name| gpa.free(name),
        .rename => |r| {
            gpa.free(r.from);
            gpa.free(r.to);
        },
    };
    n.dir_log.clearRetainingCapacity();
}

fn dupe(d: *Disk, bytes: []const u8) []u8 {
    return d.gpa.dupe(u8, bytes) catch oom();
}

fn oom() noreturn {
    @panic("norn: out of memory");
}

// ---------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------

const testing = std.testing;

fn readAll(n: *const Node) []const u8 {
    return n.data.items;
}

test "paths resolve with ., .., slashes and absolute roots" {
    var d: Disk = .init(testing.allocator, 0);
    defer d.deinit();
    const a = d.newNode(.dir, .default_dir, 0);
    d.link(d.root, "a", a, 0);
    const f = d.newNode(.file, .default_file, 0);
    d.link(a, "f", f, 0);

    try testing.expectEqual(f, try d.lookup(d.root, "a/f"));
    try testing.expectEqual(f, try d.lookup(a, "/a//./f"));
    try testing.expectEqual(f, try d.lookup(a, "../a/f"));
    try testing.expectEqual(d.root, try d.lookup(a, "/"));
    try testing.expectEqual(d.root, try d.lookup(d.root, ".."));
    try testing.expectEqual(a, try d.lookup(d.root, "a/"));
    try testing.expectError(error.NotDir, d.lookup(d.root, "a/f/"));
    try testing.expectError(error.NotDir, d.lookup(d.root, "a/f/x"));
    try testing.expectError(error.FileNotFound, d.lookup(d.root, "a/g"));
    try testing.expectError(error.FileNotFound, d.lookup(d.root, ""));
    try testing.expectError(error.BadPathName, d.lookup(d.root, "a\x00"));
    var buf: [max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("/a", try d.dirPath(a, &buf));
    try testing.expectEqualStrings("/", try d.dirPath(d.root, &buf));
}

test "crash keeps synced data and entries" {
    var d: Disk = .init(testing.allocator, 0);
    defer d.deinit();
    const f = d.newNode(.file, .default_file, 0);
    d.link(d.root, "f", f, 0);
    d.write(f, 0, "hello", 0);
    d.sync(f);
    d.sync(d.root);
    var prng: Prng = .init(1);
    d.crash(&prng);
    try testing.expectEqualStrings("hello", readAll(find(d.root, "f").?));
}

test "crash keeps a prefix of unsynced writes, torn at sector boundaries" {
    var saw_none = false;
    var saw_all = false;
    var saw_torn = false;
    for (0..200) |s| {
        var d: Disk = .init(testing.allocator, 0);
        defer d.deinit();
        const f = d.newNode(.file, .default_file, 0);
        d.link(d.root, "f", f, 0);
        d.sync(d.root);
        d.write(f, 0, &(@as([sector_size]u8, @splat('a')) ++ @as([sector_size]u8, @splat('b'))), 0);
        d.write(f, 2 * sector_size, "c", 0);
        var prng: Prng = .init(s);
        d.crash(&prng);
        const got = readAll(find(d.root, "f").?);
        // Only these shapes are allowed: nothing, a sector-aligned prefix of the first
        // write, all of it, or all of it plus the second write.
        switch (got.len) {
            0 => saw_none = true,
            sector_size => saw_torn = true,
            2 * sector_size => {},
            2 * sector_size + 1 => saw_all = true,
            else => return error.BadCrashShape,
        }
        for (got, 0..) |c, i| {
            const want: u8 = if (i < sector_size) 'a' else if (i < 2 * sector_size) 'b' else 'c';
            try testing.expectEqual(want, c);
        }
    }
    try testing.expect(saw_none and saw_all and saw_torn);
}

test "rename in one directory is atomic under crash" {
    for (0..100) |s| {
        var d: Disk = .init(testing.allocator, 0);
        defer d.deinit();
        const f = d.newNode(.file, .default_file, 0);
        d.link(d.root, "tmp", f, 0);
        d.write(f, 0, "x", 0);
        d.sync(f);
        d.sync(d.root);
        d.rename(d.root, "tmp", d.root, "final", 0);
        var prng: Prng = .init(s);
        d.crash(&prng);
        const tmp = find(d.root, "tmp");
        const fin = find(d.root, "final");
        try testing.expect((tmp == null) != (fin == null));
    }
}

test "unsynced directory entry can vanish even if the file was synced" {
    var lost = false;
    var kept = false;
    for (0..100) |s| {
        var d: Disk = .init(testing.allocator, 0);
        defer d.deinit();
        const f = d.newNode(.file, .default_file, 0);
        d.link(d.root, "f", f, 0);
        d.write(f, 0, "data", 0);
        d.sync(f);
        var prng: Prng = .init(s);
        d.crash(&prng);
        if (find(d.root, "f")) |n| {
            try testing.expectEqualStrings("data", readAll(n));
            kept = true;
        } else lost = true;
        // A lost file is unreachable, so it is freed: only the root is left.
        try testing.expectEqual(@as(usize, if (find(d.root, "f") == null) 1 else 2), d.nodes.items.len);
    }
    try testing.expect(lost and kept);
}

test "failed fsync drops pending writes for good" {
    for (0..50) |s| {
        var d: Disk = .init(testing.allocator, 0);
        defer d.deinit();
        const f = d.newNode(.file, .default_file, 0);
        d.link(d.root, "f", f, 0);
        d.sync(d.root);
        d.write(f, 0, "lost", 0);
        d.dropPending(f);
        try testing.expectEqualStrings("lost", readAll(f)); // still visible
        d.sync(f); // "succeeds", writes nothing
        var prng: Prng = .init(s);
        d.crash(&prng);
        try testing.expectEqualStrings("", readAll(find(d.root, "f").?));
    }
}

test "a directory moved between directories is never named twice after a crash" {
    for (0..100) |s| {
        var d: Disk = .init(testing.allocator, 0);
        defer d.deinit();
        const a = d.newNode(.dir, .default_dir, 0);
        const b = d.newNode(.dir, .default_dir, 0);
        const c = d.newNode(.dir, .default_dir, 0);
        d.link(d.root, "a", a, 0);
        d.link(d.root, "b", b, 0);
        d.link(a, "c", c, 0);
        for ([_]*Node{ d.root, a, b, c }) |n| d.sync(n);
        d.rename(a, "c", b, "c", 0);
        var prng: Prng = .init(s);
        d.crash(&prng);
        const in_a = find(a, "c") != null;
        const in_b = find(b, "c") != null;
        try testing.expect(!(in_a and in_b));
        if (in_a or in_b) try testing.expectEqual(@as(u32, 1), c.nlink);
    }
}
