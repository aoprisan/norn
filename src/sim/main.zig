//! The simulation runner. It runs built-in workloads (`http` starts its programs
//! unchanged with `World.spawnMain`, see `docs/main-entry.md`):
//!
//!   bank   (M1) worker pool, queue, mutex, timeouts over three hosts   src/sim/bank.zig
//!   log    (M2) a file replaced by write + rename, crashed and restarted  src/sim/log.zig
//!   echo   (M3) clients stream records to a server through a partition   src/sim/echo.zig
//!               and a server crash
//!   kv     (M5) a Raft-replicated key-value store (examples/kv) under a   src/sim/kvstore.zig
//!               nemesis; every read checked for linearizability
//!   http   (0.1) an HTTP/1.1 order service on std.http, started with     src/sim/http.zig
//!               spawnMain; idempotent retries through partitions
//!
//! Seeds:
//!   --seeds N            run N seeds (default 100), from the default first seed
//!   --random             ... from a random first seed instead (printed)
//!   --seed X             run one seed and print a summary. NORN_SEED=X does the same.
//! Faults and checks:
//!   --faults none|swarm  swarm: each seed draws its own disk and network fault mix
//!   --clock-skew         each host's clocks get an offset, a rate error and real-clock steps
//!   --fault-kinds A,B    keep only these kinds in the swarm mix (or `none`); see FaultKind
//!   --no-shrink          on a failure with swarm faults or clock skew, do not look for
//!                        the fewest fault kinds that still fail the seed the same way
//!   --buggy              the workload's known bug, to see it found and replayed
//!   --bug NAME           one of the workload's bugs by name, where it has several (kv)
//!   --self-test          run every seed twice; trace hashes must match
//!   --expect-failure     succeed only if some seed fails (CI: the --buggy bug is found)
//! Output:
//!   --trace PATH         write the full trace to PATH: of the one seed with --seed, else
//!                        of the first failing seed, run again (and checked to fail the
//!                        same way)
//!   --keep-going         do not stop at the first failure; list every failing seed
//!   --verbose            one line per seed
//!
//! Exit status: 0 all seeds passed (or, with --expect-failure, one failed), 1 a seed
//! failed, 2 bad arguments.

const std = @import("std");
const Io = std.Io;
const norn = @import("norn");
const bank = @import("bank.zig");
const log = @import("log.zig");
const echo = @import("echo.zig");
const http = @import("http.zig");
const kvstore = @import("kvstore.zig");

pub const Workload = enum { bank, log, echo, kv, http };

const Options = struct {
    workload: Workload = .bank,
    seeds: norn.Seeds = .{ .count = 100 },
    one_seed: bool = false,
    random: bool = false,
    self_test: bool = false,
    faults: norn.Faults = .none,
    clock_skew: bool = false,
    fault_kinds: norn.FaultKinds = .full,
    shrink: bool = true,
    buggy: bool = false,
    bug: ?[]const u8 = null,
    expect_failure: bool = false,
    trace_path: ?[]const u8 = null,
    keep_going: bool = false,
    verbose: bool = false,
};

const usage_text =
    \\usage: norn-sim [--workload bank|log|echo|kv|http] [--seeds N] [--random] [--seed X]
    \\                [--faults none|swarm] [--clock-skew] [--fault-kinds A,B] [--no-shrink] [--buggy] [--bug NAME] [--self-test] [--expect-failure]
    \\                [--trace PATH] [--keep-going] [--verbose]
    \\NORN_SEED=X in the environment is the same as --seed X.
    \\
;

const Flag = enum {
    @"--seeds",
    @"--seed",
    @"--random",
    @"--self-test",
    @"--buggy",
    @"--bug",
    @"--expect-failure",
    @"--workload",
    @"--faults",
    @"--clock-skew",
    @"--fault-kinds",
    @"--no-shrink",
    @"--trace",
    @"--keep-going",
    @"--verbose",
};

fn parseArgs(args: []const []const u8, env_seed: ?[]const u8, default: Workload, out: *Io.Writer) !Options {
    var o: Options = .{ .workload = default };
    if (env_seed) |text| {
        o.seeds = .{ .first = parseSeed(text) orelse {
            try out.print("NORN_SEED is not a seed: {s}\n", .{text});
            return error.Usage;
        }, .count = 1 };
        o.one_seed = true;
    }
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const flag = std.meta.stringToEnum(Flag, args[i]) orelse return usage(out);
        switch (flag) {
            .@"--random" => o.random = true,
            .@"--self-test" => o.self_test = true,
            .@"--buggy" => o.buggy = true,
            .@"--expect-failure" => o.expect_failure = true,
            .@"--keep-going" => o.keep_going = true,
            .@"--verbose" => o.verbose = true,
            .@"--clock-skew" => o.clock_skew = true,
            .@"--no-shrink" => o.shrink = false,
            .@"--seeds", .@"--seed", .@"--workload", .@"--faults", .@"--trace", .@"--bug", .@"--fault-kinds" => {
                i += 1;
                if (i >= args.len) return usage(out);
                const v = args[i];
                switch (flag) {
                    .@"--seeds" => o.seeds.count = std.fmt.parseInt(u32, v, 0) catch return usage(out),
                    .@"--seed" => {
                        o.seeds = .{ .first = parseSeed(v) orelse return usage(out), .count = 1 };
                        o.one_seed = true;
                    },
                    .@"--workload" => o.workload = std.meta.stringToEnum(Workload, v) orelse return usage(out),
                    .@"--faults" => o.faults = std.meta.stringToEnum(norn.Faults, v) orelse return usage(out),
                    .@"--trace" => o.trace_path = v,
                    .@"--bug" => o.bug = v,
                    .@"--fault-kinds" => o.fault_kinds = parseKinds(v) orelse {
                        try out.print("--fault-kinds: not a list of fault kinds: {s}; they are:", .{v});
                        inline for (@typeInfo(norn.FaultKind).@"enum".field_names) |n| try out.print(" {s}", .{n});
                        try out.writeByte('\n');
                        return error.Usage;
                    },
                    else => unreachable,
                }
            },
        }
    }
    if (o.one_seed and o.random) {
        try out.writeAll("--random picks the first of many seeds; it does not go with --seed or NORN_SEED\n");
        return error.Usage;
    }
    return o;
}

fn parseKinds(text: []const u8) ?norn.FaultKinds {
    var set: norn.FaultKinds = .empty;
    if (std.mem.eql(u8, text, "none")) return set;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |name| set.insert(std.meta.stringToEnum(norn.FaultKind, name) orelse return null);
    return set;
}

fn writeKinds(out: *Io.Writer, set: norn.FaultKinds) !void {
    if (set.count() == 0) return out.writeAll("none");
    var first = true;
    var it = set.iterator();
    while (it.next()) |k| {
        if (!first) try out.writeByte(',');
        try out.writeAll(@tagName(k));
        first = false;
    }
}

fn parseSeed(text: []const u8) ?u64 {
    const s = std.fmt.parseInt(u64, text, 0) catch return null;
    return if (s == 0) null else s; // 0 means "pick one" to World; a run must name its seed
}

fn usage(out: *Io.Writer) error{ Usage, WriteFailed } {
    try out.writeAll(usage_text);
    return error.Usage;
}

/// `std.log` from simulated code goes to its host: into the trace and the failure report.
pub const std_options: std.Options = .{ .logFn = norn.logFn };

pub fn main(init: std.process.Init) !u8 {
    return mainWith(init, .bank);
}

/// `zig build demo` is this runner with the kv workload as the default.
pub fn mainWith(init: std.process.Init, default: Workload) !u8 {
    var out_buf: [4096]u8 = undefined;
    // Streaming: positional writes would overwrite earlier output when stdout is a file.
    var fw = Io.File.stdout().writerStreaming(init.io, &out_buf);
    const out = &fw.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var opts = parseArgs(args, init.environ_map.get("NORN_SEED"), default, out) catch |err| switch (err) {
        error.Usage => return 2,
        else => |e| return e,
    };
    if (opts.random) {
        // Real entropy, outside the simulation; the seed is printed, so the run replays.
        var bytes: [8]u8 = undefined;
        init.io.random(&bytes);
        opts.seeds.first = std.mem.readInt(u64, &bytes, .little) | 1;
        try out.print("first seed 0x{x:0>16} (random)\n", .{opts.seeds.first});
    }
    const r: Runner = .{ .gpa = init.gpa, .io = init.io, .opts = opts, .out = out };
    const status = switch (opts.workload) {
        inline else => |wl| r.runSeeds(wl),
    } catch |err| switch (err) {
        // stdout closed (e.g. piped into `head`): nothing more to say.
        error.WriteFailed => return 1,
        error.TraceFile => return 2,
        else => |e| return e,
    };
    return status;
}

fn WorkloadOf(comptime wl: Workload) type {
    return switch (wl) {
        .bank => bank,
        .log => log,
        .echo => echo,
        .kv => kvstore,
        .http => http,
    };
}

const Outcome = struct {
    hash: u64,
    err: ?anyerror,
    /// For `error.TaskFailed`, the error the task returned (a static string).
    task_err: ?[]const u8 = null,
    active: norn.FaultKinds,

    /// Fails the way `o` did: the same error, and for a failed task the same task error.
    fn sameFailure(a: Outcome, o: Outcome) bool {
        if (a.err == null or o.err == null or a.err.? != o.err.?) return false;
        if (a.task_err == null or o.task_err == null) return a.task_err == null and o.task_err == null;
        return std.mem.eql(u8, a.task_err.?, o.task_err.?);
    }
};

const Runner = struct {
    gpa: std.mem.Allocator,
    io: Io,
    opts: Options,
    out: *Io.Writer,

    const Report = enum { none, line, full };

    /// Runs one seed. On failure, prints what `report` asks for.
    fn runOne(r: Runner, comptime wl: Workload, seed: u64, trace_out: ?*Io.Writer, report: Report) !Outcome {
        const W = WorkloadOf(wl);
        const w = try norn.World.init(r.gpa, .{
            .seed = seed,
            .hosts = W.hosts,
            .faults = r.opts.faults,
            .clock_skew = r.opts.clock_skew,
            .fault_kinds = r.opts.fault_kinds,
            .trace_out = trace_out,
        });
        defer w.deinit();
        const err: ?anyerror = if (W.scenario(w)) |_| null else |e| e;
        if (err) |e| if (report != .none) {
            try r.out.print("seed 0x{x:0>16} FAIL: error.{t}: ", .{ seed, e });
            try W.summary(r.out);
            try r.out.writeByte('\n');
            if (report == .full) try w.writeReport(r.out);
        };
        return .{
            .hash = w.traceHash(),
            .err = err,
            .task_err = if (w.failure) |f| f.err else null,
            .active = w.activeFaults(),
        };
    }

    fn replayCommand(r: Runner, comptime wl: Workload, seed: u64) !void {
        try r.out.print("replay: zig build sim -- --workload {t} --seed 0x{x:0>16}", .{ wl, seed });
        if (r.opts.faults == .swarm) try r.out.writeAll(" --faults swarm");
        if (r.opts.clock_skew) try r.out.writeAll(" --clock-skew");
        if (r.opts.faults == .swarm and r.opts.fault_kinds.count() != norn.FaultKinds.len) {
            try r.out.writeAll(" --fault-kinds ");
            try writeKinds(r.out, r.opts.fault_kinds);
        }
        if (r.opts.buggy) try r.out.writeAll(" --buggy");
        if (r.opts.bug) |b| try r.out.print(" --bug {s}", .{b});
        try r.out.print(" --trace trace-0x{x:0>16}.log\n", .{seed});
    }

    /// Runs `seed` with the full trace going to the file at `path`.
    fn writeTrace(r: Runner, comptime wl: Workload, seed: u64, path: []const u8) !Outcome {
        const file = Io.Dir.cwd().createFile(r.io, path, .{}) catch |err| {
            try r.out.print("--trace: cannot create {s}: error.{t}\n", .{ path, err });
            return error.TraceFile;
        };
        defer file.close(r.io);
        var buf: [64 * 1024]u8 = undefined;
        var tw = file.writer(r.io, &buf);
        const t = &tw.interface;
        const skew = if (r.opts.clock_skew) ", clock skew" else "";
        const buggy = if (r.opts.buggy) ", buggy" else "";
        try t.print("# norn trace: workload {t}, seed 0x{x:0>16}, faults {t}{s}{s}\n", .{ wl, seed, r.opts.faults, skew, buggy });
        if (r.opts.faults == .swarm and r.opts.fault_kinds.count() != norn.FaultKinds.len) {
            try t.writeAll("# fault kinds kept: ");
            try writeKinds(t, r.opts.fault_kinds);
            try t.writeByte('\n');
        }
        try t.writeAll("# step, virtual time, host, task, event\n");
        const o = try r.runOne(wl, seed, t, .none);
        if (o.err) |err| {
            try t.print("# FAIL: error.{t}\n", .{err});
        } else try t.writeAll("# ok\n");
        try t.print("# trace hash 0x{x:0>16}\n", .{o.hash});
        t.flush() catch {
            try r.out.print("--trace: writing {s} failed: error.{t}\n", .{ path, tw.err.? });
            return error.TraceFile;
        };
        try r.out.print("trace written to {s}\n", .{path});
        return o;
    }

    /// Greedy shrinking: turns off one fault kind at a time, and the clock skew, keeping
    /// each change under which the seed still fails with the same error. Repeats until
    /// nothing more can go. Leaves the result in `r.opts`; returns the hash of the last
    /// failing run, or null if nothing could go.
    fn shrink(r: *Runner, comptime wl: Workload, seed: u64, failed: Outcome) !?u64 {
        var keep = failed.active;
        var skew = r.opts.clock_skew;
        var runs: u32 = 0;
        var hash: ?u64 = null;
        var changed = true;
        while (changed) {
            changed = false;
            var snapshot = keep;
            var it = snapshot.iterator();
            while (it.next()) |k| {
                var trial = r.*;
                trial.opts.fault_kinds = keep;
                trial.opts.fault_kinds.remove(k);
                trial.opts.clock_skew = skew;
                const o = try trial.runOne(wl, seed, null, .none);
                runs += 1;
                if (o.sameFailure(failed)) {
                    keep.remove(k);
                    hash = o.hash;
                    changed = true;
                }
            }
            if (skew) {
                var trial = r.*;
                trial.opts.fault_kinds = keep;
                trial.opts.clock_skew = false;
                const o = try trial.runOne(wl, seed, null, .none);
                runs += 1;
                if (o.sameFailure(failed)) {
                    skew = false;
                    hash = o.hash;
                    changed = true;
                }
            }
        }
        const out = r.out;
        try out.print("shrunk in {d} runs: error.{t}", .{ runs, failed.err.? });
        if (failed.task_err) |e| try out.print(" (task: error.{s})", .{e});
        try out.writeAll(" needs ");
        if (r.opts.faults == .swarm) {
            try out.writeAll("fault kinds ");
            try writeKinds(out, keep);
            if (keep.count() < failed.active.count()) try out.print(" (of {d} drawn)", .{failed.active.count()});
        }
        if (r.opts.clock_skew) {
            if (r.opts.faults == .swarm) try out.writeAll(", ");
            try out.writeAll(if (skew) "clock skew" else "no clock skew");
        }
        try out.writeByte('\n');
        if (hash != null) {
            r.opts.fault_kinds = keep;
            r.opts.clock_skew = skew;
        }
        return hash;
    }

    fn runSeeds(r_in: Runner, comptime wl: Workload) !u8 {
        var r = r_in;
        const W = WorkloadOf(wl);
        W.buggy = r.opts.buggy;
        if (r.opts.bug) |name| {
            if (!@hasDecl(W, "Bug")) {
                try r.out.print("--bug: workload {t} has one bug; use --buggy\n", .{wl});
                return 2;
            }
            W.bug = std.meta.stringToEnum(W.Bug, name) orelse {
                try r.out.print("--bug: workload {t} has no bug named {s}; it has:", .{ wl, name });
                inline for (@typeInfo(W.Bug).@"enum".field_names[1..]) |n| try r.out.print(" {s}", .{n});
                try r.out.writeByte('\n');
                return 2;
            };
        }
        const out = r.out;
        const opts = r.opts;

        if (opts.one_seed) {
            const seed = opts.seeds.first;
            const o = if (opts.trace_path) |p| try r.writeTrace(wl, seed, p) else try r.runOne(wl, seed, null, .full);
            if (opts.self_test) {
                const again = try r.runOne(wl, seed, null, .none);
                if (again.hash != o.hash) return r.notDeterministic(seed, o.hash, again.hash);
            }
            if (o.err != null) {
                // The traced run reports nothing on stdout; the untraced one does.
                if (opts.trace_path != null) _ = try r.runOne(wl, seed, null, .full);
                try r.replayCommand(wl, seed);
                return if (opts.expect_failure) 0 else 1;
            }
            try out.print("seed 0x{x:0>16} ok: ", .{seed});
            try W.summary(out);
            try out.print(", trace hash 0x{x:0>16}\n", .{o.hash});
            return if (opts.expect_failure) 1 else 0;
        }

        var digest: std.hash.Wyhash = .init(0);
        var failed: u32 = 0;
        var listed: [20]u64 = undefined;
        for (0..opts.seeds.count) |i| {
            const seed = opts.seeds.get(@intCast(i));
            const o = try r.runOne(wl, seed, null, if (failed == 0) .full else .line);
            if (opts.self_test) {
                const again = try r.runOne(wl, seed, null, .none);
                if (again.hash != o.hash) return r.notDeterministic(seed, o.hash, again.hash);
            }
            if (o.err == null) {
                if (opts.verbose) {
                    try out.print("seed 0x{x:0>16} ok: ", .{seed});
                    try W.summary(out);
                    try out.writeByte('\n');
                }
                var le: [8]u8 = undefined;
                std.mem.writeInt(u64, &le, o.hash, .little);
                digest.update(&le);
                continue;
            }
            if (failed < listed.len) listed[failed] = seed;
            failed += 1;
            if (failed == 1) {
                var expect_hash = o.hash;
                if (opts.shrink and (opts.faults == .swarm or opts.clock_skew)) {
                    if (try r.shrink(wl, seed, o)) |h| expect_hash = h;
                }
                if (opts.trace_path) |p| {
                    // Doubles as a replay check: the traced run must fail the same way.
                    const again = try r.writeTrace(wl, seed, p);
                    if (again.hash != expect_hash) return r.notDeterministic(seed, expect_hash, again.hash);
                }
                try r.replayCommand(wl, seed);
                if (opts.expect_failure) {
                    try out.print("found the expected failure after {d} seed(s)\n", .{i + 1});
                    return 0;
                }
            }
            if (!opts.keep_going) return 1;
        }
        if (failed > 0) {
            try out.print("{d} of {d} seeds failed:", .{ failed, opts.seeds.count });
            for (listed[0..@min(failed, listed.len)]) |s| try out.print(" 0x{x:0>16}", .{s});
            try out.writeAll(if (failed > listed.len) " ...\n" else "\n");
            return 1;
        }
        if (opts.expect_failure) {
            try out.print("{d} seeds passed, but a failure was expected\n", .{opts.seeds.count});
            return 1;
        }
        try out.print("{d} seeds ok{s}, digest 0x{x:0>16}\n", .{
            opts.seeds.count, if (opts.self_test) " (each run twice, trace hashes equal)" else "", digest.final(),
        });
        return 0;
    }

    fn notDeterministic(r: Runner, seed: u64, a: u64, b: u64) !u8 {
        try r.out.print("seed 0x{x:0>16} NOT DETERMINISTIC: trace hash 0x{x:0>16} then 0x{x:0>16}\n", .{ seed, a, b });
        return 1;
    }
};
