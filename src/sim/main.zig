//! The simulation runner. Until M4 it runs built-in workloads:
//!
//!   bank   (M1) worker pool, queue, mutex, timeouts over three hosts   src/sim/bank.zig
//!   log    (M2) a file replaced by write + rename, crashed and restarted  src/sim/log.zig
//!   echo   (M3) clients stream records to a server through a partition   src/sim/echo.zig
//!               and a server crash
//!
//!   norn-sim [--workload bank|log|echo] --seeds N   run N seeds
//!   norn-sim --seed 0xX                        run one seed and print a summary
//!   norn-sim --self-test                       run every seed twice; trace hashes must match
//!   norn-sim --buggy                           the workload's known bug (to see it found
//!                                              and replayed)
//!   norn-sim --expect-failure                  succeed only if some seed fails (CI check
//!                                              that norn finds the --buggy bug)

const std = @import("std");
const Io = std.Io;
const norn = @import("norn");
const bank = @import("bank.zig");
const log = @import("log.zig");
const echo = @import("echo.zig");

const Workload = enum { bank, log, echo };

const Options = struct {
    workload: Workload = .bank,
    seeds: norn.Seeds = .{ .count = 100 },
    one_seed: bool = false,
    self_test: bool = false,
    faults: norn.Faults = .none,
    buggy: bool = false,
    expect_failure: bool = false,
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
            o.buggy = true;
        } else if (std.mem.eql(u8, a, "--expect-failure")) {
            o.expect_failure = true;
        } else if (std.mem.eql(u8, a, "--workload")) {
            i += 1;
            if (i >= args.len) return usage(out);
            o.workload = std.meta.stringToEnum(Workload, args[i]) orelse return usage(out);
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
    try out.writeAll("usage: norn-sim [--workload bank|log|echo] [--seeds N] [--seed X] [--self-test] " ++
        "[--faults none|swarm] [--buggy] [--expect-failure]\n");
    return error.Usage;
}

pub fn main(init: std.process.Init) !u8 {
    var out_buf: [4096]u8 = undefined;
    var fw = Io.File.stdout().writer(init.io, &out_buf);
    const out = &fw.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const opts = parseArgs(args, out) catch |err| switch (err) {
        error.Usage => return 2,
        else => |e| return e,
    };
    return switch (opts.workload) {
        inline else => |wl| runSeeds(wl, init.gpa, opts, out),
    };
}

fn runSeeds(comptime wl: Workload, gpa: std.mem.Allocator, opts: Options, out: *Io.Writer) !u8 {
    const W = switch (wl) {
        .bank => bank,
        .log => log,
        .echo => echo,
    };
    W.buggy = opts.buggy;
    var digest: std.hash.Wyhash = .init(0);
    for (0..opts.seeds.count) |i| {
        const seed = opts.seeds.get(@intCast(i));
        const runs: usize = if (opts.self_test) 2 else 1;
        var hashes: [2]u64 = undefined;
        for (hashes[0..runs]) |*h| {
            const w = try norn.World.init(gpa, .{ .seed = seed, .hosts = W.hosts, .faults = opts.faults });
            defer w.deinit();
            W.scenario(w) catch |err| {
                try out.print("seed 0x{x:0>16} FAIL: error.{t}: ", .{ seed, err });
                try W.summary(out);
                try out.writeByte('\n');
                try w.writeReport(out);
                try out.print("replay: zig build sim -- --workload {t} --seed 0x{x:0>16}{s}{s}\n", .{
                    wl,
                    seed,
                    if (opts.faults == .swarm) " --faults swarm" else "",
                    if (opts.buggy) " --buggy" else "",
                });
                if (opts.expect_failure) {
                    try out.print("found the expected failure after {d} seed(s)\n", .{i + 1});
                    return 0;
                }
                return 1;
            };
            h.* = w.traceHash();
            if (opts.one_seed and h == &hashes[0]) {
                try out.print("seed 0x{x:0>16} ok: ", .{seed});
                try W.summary(out);
                try out.print(", trace hash 0x{x:0>16}\n", .{h.*});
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
    if (opts.expect_failure) {
        try out.print("{d} seeds passed, but a failure was expected\n", .{opts.seeds.count});
        return 1;
    }
    try out.print("{d} seeds ok{s}, digest 0x{x:0>16}\n", .{
        opts.seeds.count, if (opts.self_test) " (each run twice, trace hashes equal)" else "", digest.final(),
    });
    return 0;
}
