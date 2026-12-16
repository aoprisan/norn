//! M2 tests: the file system ops seen through plain `std.Io.Dir` / `std.Io.File` code,
//! locks, crash and restart, swarm disk faults. The crash model itself is unit-tested in
//! `Disk.zig`.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const World = @import("World.zig");
const harness = @import("test_harness.zig");

const one_host: []const []const u8 = &.{"a"};

// ---------------------------------------------------------------------------------------

const FsBasics = struct {
    var finished = false;

    fn main(io: Io) !void {
        const cwd = Io.Dir.cwd();
        var buf: [64]u8 = undefined;

        try cwd.createDirPath(io, "data/sub");
        try testing.expectEqual(.existed, try cwd.createDirPathStatus(io, "data/sub", .default_dir));
        try cwd.writeFile(io, .{ .sub_path = "data/b.txt", .data = "bee" });
        try cwd.writeFile(io, .{ .sub_path = "data/a.txt", .data = "hello world" });
        try testing.expectEqualStrings("hello world", try cwd.readFile(io, "data/a.txt", &buf));

        // Positional I/O and truncation.
        {
            const f = try cwd.openFile(io, "data/a.txt", .{ .mode = .read_write });
            defer f.close(io);
            try f.writePositionalAll(io, "HELLO", 0);
            try f.setLength(io, 8);
            try testing.expectEqual(8, try f.length(io));
            const n = try f.readPositionalAll(io, &buf, 6);
            try testing.expectEqualStrings("wo", buf[0..n]);
        }
        try testing.expectEqualStrings("HELLO wo", try cwd.readFile(io, "data/a.txt", &buf));

        // Buffered streaming writer and reader.
        {
            const f = try cwd.createFile(io, "data/log", .{ .read = true });
            defer f.close(io);
            var wbuf: [8]u8 = undefined;
            var fw = f.writer(io, &wbuf);
            for (0..5) |i| try fw.interface.print("line {d}\n", .{i});
            try fw.interface.flush();
        }
        try testing.expectEqualStrings("line 0\nline 1\nline 2\nline 3\nline 4\n", try cwd.readFile(io, "data/log", &buf));

        // Listing is sorted by name.
        {
            var d = try cwd.openDir(io, "data", .{ .iterate = true });
            defer d.close(io);
            var it = d.iterate();
            const want = [_]struct { []const u8, Io.File.Kind }{
                .{ "a.txt", .file }, .{ "b.txt", .file }, .{ "log", .file }, .{ "sub", .directory },
            };
            for (want) |x| {
                const e = (try it.next(io)).?;
                try testing.expectEqualStrings(x[0], e.name);
                try testing.expectEqual(x[1], e.kind);
            }
            try testing.expectEqual(null, try it.next(io));
        }

        // Errors as POSIX gives them.
        try testing.expectError(error.FileNotFound, cwd.openFile(io, "nope", .{}));
        try testing.expectError(error.PathAlreadyExists, cwd.createDir(io, "data", .default_dir));
        try testing.expectError(error.NotDir, cwd.openDir(io, "data/a.txt", .{}));
        try testing.expectError(error.IsDir, cwd.openFile(io, "data", .{ .mode = .write_only }));
        try testing.expectError(error.DirNotEmpty, cwd.deleteDir(io, "data"));
        try testing.expectError(error.IsDir, cwd.deleteFile(io, "data/sub"));
        try testing.expectError(error.PathAlreadyExists, cwd.createFile(io, "data/a.txt", .{ .exclusive = true }));
        try testing.expectError(error.DirNotEmpty, cwd.rename("data/sub", cwd, "data", io));
        try testing.expectError(error.BadPathName, cwd.rename("data", cwd, "data/sub/x", io));

        // Rename across directories, then delete.
        try cwd.rename("data/b.txt", cwd, "data/sub/c.txt", io);
        try testing.expectError(error.FileNotFound, cwd.access(io, "data/b.txt", .{}));
        try testing.expectEqualStrings("bee", try cwd.readFile(io, "data/sub/c.txt", &buf));
        try testing.expectError(error.PathAlreadyExists, cwd.renamePreserve("data/a.txt", cwd, "data/sub/c.txt", io));
        try cwd.deleteFile(io, "data/sub/c.txt");
        try cwd.deleteDir(io, "data/sub");

        // Hard links share the node.
        try cwd.hardLink("data/a.txt", cwd, "data/a2.txt", io, .{});
        const st = try cwd.statFile(io, "data/a2.txt", .{});
        try testing.expectEqual(.file, st.kind);
        try testing.expectEqual(8, st.size);
        try testing.expectEqual(2, st.nlink);

        // File.Atomic, the std way to replace a file.
        {
            var af = try cwd.createFileAtomic(io, "data/a.txt", .{ .replace = true });
            defer af.deinit(io);
            try af.file.writeStreamingAll(io, "v2");
            try af.replace(io);
        }
        try testing.expectEqualStrings("v2", try cwd.readFile(io, "data/a.txt", &buf));
        try testing.expectEqualStrings("HELLO wo", try cwd.readFile(io, "data/a2.txt", &buf));

        // Per-host current directory.
        try std.process.setCurrentPath(io, "data");
        const n = try std.process.currentPath(io, &buf);
        try testing.expectEqualStrings("/data", buf[0..n]);
        try testing.expectEqualStrings("v2", try cwd.readFile(io, "a.txt", &buf));
        try std.process.setCurrentPath(io, "..");

        finished = true;
    }

    fn scenario(w: *World) !void {
        finished = false;
        try w.spawn("a", main, .{w.io("a")});
        try w.runUntil(done2, .fromSeconds(10));
    }

    fn done2() bool {
        return finished;
    }
};

test "file system ops behave like POSIX through std.Io.Dir and std.Io.File" {
    try harness.expectDeterministic(FsBasics.scenario, one_host, harness.determinism_seeds, .must_vary);
}

test "each host has its own file system" {
    const S = struct {
        fn write(io: Io, data: []const u8) !void {
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = "f", .data = data });
        }
        fn scenario(w: *World) !void {
            try w.spawn("a", write, .{ w.io("a"), "on a" });
            try w.spawn("b", write, .{ w.io("b"), "on b" });
            try w.runFor(.fromSeconds(1));
            var buf: [8]u8 = undefined;
            // The scenario can read a host's disk directly; it never waits.
            try testing.expectEqualStrings("on a", try Io.Dir.cwd().readFile(w.io("a"), "f", &buf));
            try testing.expectEqualStrings("on b", try Io.Dir.cwd().readFile(w.io("b"), "f", &buf));
        }
    };
    try harness.expectDeterministic(S.scenario, &.{ "a", "b" }, harness.determinism_seeds, .must_vary);
}

// ---------------------------------------------------------------------------------------

const Locks = struct {
    var try_lock_failed = false;

    fn worker(io: Io) anyerror!void {
        const cwd = Io.Dir.cwd();
        for (0..5) |_| {
            const f = try cwd.openFile(io, "counter", .{ .mode = .read_write, .lock = .exclusive });
            defer f.close(io);
            var buf: [16]u8 = undefined;
            const n = try f.readPositionalAll(io, &buf, 0);
            const v = try std.fmt.parseInt(u32, buf[0..n], 10);
            try io.sleep(.fromMicroseconds(10), .awake); // hold the lock across a wait
            const text = try std.fmt.bufPrint(&buf, "{d}", .{v + 1});
            try f.setLength(io, 0);
            try f.writePositionalAll(io, text, 0);
        }
    }

    fn prober(io: Io) anyerror!void {
        const f = try Io.Dir.cwd().openFile(io, "counter", .{});
        defer f.close(io);
        for (0..20) |_| {
            if (try f.tryLock(io, .shared)) {
                f.unlock(io);
            } else try_lock_failed = true;
            try io.sleep(.fromMicroseconds(7), .awake);
        }
    }

    fn main(io: Io) !void {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = "counter", .data = "0" });
        var workers: [4]Io.Future(anyerror!void) = undefined;
        for (&workers) |*f| f.* = io.async(worker, .{io});
        var probe = io.async(prober, .{io});
        for (&workers) |*f| try f.await(io);
        try probe.await(io);
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings("20", try Io.Dir.cwd().readFile(io, "counter", &buf));
    }

    fn scenario(w: *World) !void {
        try_lock_failed = false;
        try w.spawn("a", main, .{w.io("a")});
        try w.runFor(.fromSeconds(1));
        if (!try_lock_failed) return error.TryLockNeverContended;
    }
};

test "flock serialises read-modify-write across tasks" {
    try harness.expectDeterministic(Locks.scenario, one_host, harness.determinism_seeds, .must_vary);
}

// ---------------------------------------------------------------------------------------

/// A counter file replaced after every increment. Done right, it is: fsync the new file,
/// rename, fsync the directory, and only then acknowledge.
const Counter = struct {
    var sync_file = true;
    var sync_dir = true;
    var acked: u32 = 0;
    var checked = false;

    fn writer(io: Io) !void {
        const cwd = Io.Dir.cwd();
        var i: u32 = 1;
        while (true) : (i += 1) {
            var buf: [16]u8 = undefined;
            var af = try cwd.createFileAtomic(io, "counter", .{ .replace = true });
            defer af.deinit(io);
            try af.file.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "{d}", .{i}));
            if (sync_file) try af.file.sync(io);
            try af.replace(io);
            if (sync_dir) {
                const d = try cwd.openFile(io, ".", .{});
                defer d.close(io);
                try d.sync(io);
            }
            acked = i;
            var jitter: [1]u8 = undefined;
            io.random(&jitter);
            try io.sleep(.fromMicroseconds(50 + @as(i64, jitter[0])), .awake);
        }
    }

    fn check(io: Io) !void {
        defer checked = true;
        var buf: [16]u8 = undefined;
        const text = Io.Dir.cwd().readFile(io, "counter", &buf) catch |err| switch (err) {
            error.FileNotFound => if (acked == 0) return else return error.AckedWriteLost,
            else => return err,
        };
        const v = std.fmt.parseInt(u32, text, 10) catch return error.AckedWriteLost;
        if (v < acked) return error.AckedWriteLost;
    }

    fn scenario(w: *World) !void {
        acked = 0;
        checked = false;
        try w.spawn("a", writer, .{w.io("a")});
        try w.runFor(.fromMilliseconds(5));
        try w.crash("a");
        try w.restart("a", check, .{w.io("a")});
        try w.runFor(.fromSeconds(1));
        if (!checked) return error.CheckDidNotRun;
    }
};

test "fsync file, rename, fsync dir: acknowledged writes survive every crash" {
    try harness.expectDeterministic(Counter.scenario, one_host, harness.determinism_seeds, .must_vary);
}

test "write then rename without fsync: norn finds the lost write" {
    try expectLostWrite(false, false);
}

test "fsync of the file alone is not enough: the rename can be lost" {
    try expectLostWrite(true, false);
}

test "fsync of the directory alone is not enough: the data can be lost" {
    try expectLostWrite(false, true);
}

fn expectLostWrite(sync_file: bool, sync_dir: bool) !void {
    Counter.sync_file = sync_file;
    Counter.sync_dir = sync_dir;
    defer {
        Counter.sync_file = true;
        Counter.sync_dir = true;
    }
    var lost: u32 = 0;
    const seeds: @import("root.zig").Seeds = .{};
    for (0..harness.determinism_seeds) |i| {
        const w = try World.init(testing.allocator, .{ .seed = seeds.get(@intCast(i)), .hosts = one_host });
        defer w.deinit();
        Counter.scenario(w) catch |err| switch (err) {
            error.TaskFailed => {
                try testing.expectEqualStrings("AckedWriteLost", w.failure.?.err);
                lost += 1;
                continue;
            },
            else => return err,
        };
    }
    try testing.expect(lost > 0);
}

// ---------------------------------------------------------------------------------------

const CrashRestart = struct {
    var survived = false;
    var restarted = false;

    fn member(io: Io, ev: *Io.Event) void {
        ev.wait(io) catch {};
    }

    fn sleeper(io: Io) !void {
        // State a crash must tear down: a group, futex waiters, a timer, an open file
        // holding a lock.
        const f = try Io.Dir.cwd().createFile(io, "lock", .{ .lock = .exclusive });
        _ = f;
        var ev: Io.Event = .unset;
        var g: Io.Group = .init;
        for (0..3) |_| g.async(io, member, .{ io, &ev });
        try io.sleep(.fromSeconds(10), .awake);
        survived = true;
        ev.set(io);
        try g.await(io);
    }

    fn after(io: Io) !void {
        // The lock died with the crash.
        const f = try Io.Dir.cwd().openFile(io, "lock", .{ .lock = .exclusive, .lock_nonblocking = true });
        f.close(io);
        restarted = true;
    }

    fn scenario(w: *World) !void {
        survived = false;
        restarted = false;
        try w.spawn("a", sleeper, .{w.io("a")});
        try w.runFor(.fromMilliseconds(1));
        try w.crash("a");
        try testing.expectError(error.HostDown, w.crash("a"));
        try testing.expectError(error.HostDown, w.spawn("a", after, .{w.io("a")}));
        try w.runFor(.fromSeconds(20));
        try testing.expect(!survived);
        // The scenario can recreate the file while the host is down.
        try Io.Dir.cwd().writeFile(w.io("a"), .{ .sub_path = "lock", .data = "" });
        try w.restart("a", after, .{w.io("a")});
        try testing.expectError(error.HostUp, w.restart("a", after, .{w.io("a")}));
        try w.runFor(.fromSeconds(1));
        try testing.expect(restarted);
        try testing.expect(!survived);
    }
};

test "crash stops a host's tasks, restart starts it again" {
    try harness.expectDeterministic(CrashRestart.scenario, one_host, harness.determinism_seeds, .must_vary);
}

// ---------------------------------------------------------------------------------------

/// A program that tolerates disk errors: retries, and checks what it reads back.
const Flaky = struct {
    var errors: u32 = 0;

    fn main(io: Io) !void {
        const cwd = Io.Dir.cwd();
        var buf: [64]u8 = undefined;
        for (0..20) |i| {
            const want = try std.fmt.bufPrint(&buf, "record {d}", .{i});
            var copy: [64]u8 = undefined;
            const want_copy = copy[0..want.len];
            @memcpy(want_copy, want);
            cwd.writeFile(io, .{ .sub_path = "f", .data = want_copy }) catch {
                errors += 1;
                continue;
            };
            var rbuf: [64]u8 = undefined;
            const got = cwd.readFile(io, "f", &rbuf) catch {
                errors += 1;
                continue;
            };
            // Short writes, short reads and bit flips show up as a mismatch.
            if (!std.mem.eql(u8, got, want_copy)) errors += 1;
            const f = cwd.openFile(io, "f", .{}) catch continue;
            defer f.close(io);
            f.sync(io) catch {
                errors += 1;
            };
        }
    }

    fn scenario(w: *World) !void {
        errors = 0;
        try w.spawn("a", main, .{w.io("a")});
        try w.runFor(.fromSeconds(10));
    }
};

test "swarm disk faults are deterministic per seed" {
    try harness.expectDeterministicFaults(Flaky.scenario, one_host, harness.determinism_seeds, .must_vary, .swarm);
}

test "swarm faults fire on some seeds and not on others" {
    const seeds: @import("root.zig").Seeds = .{};
    var with = false;
    var without = false;
    for (0..50) |i| {
        const w = try World.init(testing.allocator, .{ .seed = seeds.get(@intCast(i)), .hosts = one_host, .faults = .swarm });
        defer w.deinit();
        try Flaky.scenario(w);
        if (Flaky.errors > 0) with = true else without = true;
    }
    try testing.expect(with and without);
}
