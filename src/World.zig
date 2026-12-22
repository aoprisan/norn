//! A simulated world: hosts, tasks, the seeded scheduler, the virtual clock and the trace.
//!
//! Everything runs on the calling OS thread. Tasks are fibers; the scenario (the code that
//! calls `runFor` / `runUntil`) runs on the original stack and drives the scheduler.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const assert = std.debug.assert;

const fiber = @import("fiber.zig");
const Prng = @import("Prng.zig");
const Trace = @import("Trace.zig");
const Disk = @import("Disk.zig");
const Net = @import("Net.zig");
const root = @import("root.zig");

const World = @This();

pub const Duration = Io.Duration;
pub const Timestamp = Io.Timestamp;

pub const Faults = enum {
    none,
    /// Each seed draws its own fault mix. Disk: errors, short reads and writes, bit flips,
    /// failed fsyncs, a slow disk. Network: resets, short writes, split segments, latency
    /// spikes, hosts cut off for a while. Crashes are never random; the scenario calls
    /// `crash`. `heal` turns every fault off.
    swarm,
};

/// Every fault `.swarm` can draw. A seed draws its mix from all of them; `Config.fault_kinds`
/// turns some off afterwards, which is how the runner shrinks a failure to the faults it
/// needs.
pub const FaultKind = enum {
    disk_write_error,
    disk_short_write,
    disk_read_error,
    disk_short_read,
    disk_bit_flip,
    disk_sync_error,
    disk_no_space,
    disk_slow,
    net_reset,
    net_short_write,
    net_split,
    net_spike,
    net_weather,
    net_drop,
    net_duplicate,
};
pub const FaultKinds = std.EnumSet(FaultKind);

pub const Config = struct {
    /// 0 picks `default_seed`. The seed is always printed with a failure.
    seed: u64 = 0,
    hosts: []const []const u8,
    faults: Faults = .none,
    max_steps: u64 = 50_000_000,
    max_virtual_time: Duration = .fromSeconds(3600),
    stack_size: usize = 256 * 1024,
    trace: Trace.Mode = .ring,
    /// Receives every trace event as a text line while the world runs (the full trace;
    /// `--trace` in the runner). Write errors stop the output, never the run.
    trace_out: ?*Io.Writer = null,
    /// Each host's clocks get their own offset and rate error (up to 200ppm), and its real
    /// clock is stepped now and then, as NTP does, sometimes backwards. Monotonic clocks
    /// stay monotonic. Off by default, so that a seed replays as it did before.
    clock_skew: bool = false,
    /// With `.swarm`, the fault kinds allowed to stay in the drawn mix. Applied after the
    /// draw, so the rates of the kinds that stay are the ones the seed drew.
    fault_kinds: FaultKinds = .full,
};

pub const default_seed: u64 = 0x9e3779b97f4a7c15;

pub const InitError = error{ OutOfMemory, TooManyHosts, DuplicateHost };
pub const SpawnError = error{ OutOfMemory, UnknownHost, HostDown };
pub const CrashError = error{ UnknownHost, HostDown };
pub const PartitionError = error{UnknownHost};
pub const RestartError = error{ OutOfMemory, UnknownHost, HostUp };
pub const SpawnMainError = error{ OutOfMemory, UnknownHost, HostDown, MainRunning };

/// How `spawnMain` starts a program.
pub const MainOptions = struct {
    /// argv. Empty means `{ host name }`.
    args: []const []const u8 = &.{},
    /// The whole environment. Nothing is inherited from the real process.
    env: []const EnvVar = &.{},
    on_error: OnError = .fail,
    /// What to do with `init.gpa` memory still allocated when `main` returns. The arena,
    /// argv and environment are freed by norn and never count.
    on_leak: OnLeak = .fail,

    pub const EnvVar = struct { name: []const u8, value: []const u8 };
    pub const OnLeak = enum {
        /// The run fails with `error.TaskFailed` (task error `MemoryLeak`), like a test
        /// using `std.testing.allocator`.
        fail,
        /// One line on the real stderr, with host and seed; the run goes on.
        warn,
        /// Only the trace records it.
        ignore,
    };
    pub const OnError = enum {
        /// An error returned by `main` fails the run with `error.TaskFailed`.
        fail,
        /// Like start.zig: "error: Name" on the host's stderr and exit code 1.
        exit,
    };
};
pub const RunError = error{
    /// A task started with `spawn` returned an error.
    TaskFailed,
    /// Nothing can run, no timer is pending, and the condition is still false.
    Deadlock,
    /// `runUntil`'s timeout passed before the condition became true.
    Timeout,
    StepLimitExceeded,
    TimeLimitExceeded,
};

gpa: Allocator,
config: Config,
seed_value: u64,
/// Every scheduling decision comes from this stream, nothing else.
sched_prng: Prng,
/// Fault injection and crash outcomes. A separate stream, so that enabling a fault does
/// not shift the schedule by itself.
fault_prng: Prng,
disk_faults: DiskFaults,
/// The fault mix this seed drew, kept for the report after `heal` clears it.
drawn: struct { disk: DiskFaults, net: Net.Faults },
net: Net,
/// Reused buffer for `Net.fire` results.
net_fired: std.ArrayList(Net.Fired) = .empty,
trace: Trace,
step: u64 = 0,
/// Virtual nanoseconds since the world started.
vt: u64 = 0,
clock_base: ClockBase,
hosts: []Host,

runnable: std.ArrayList(*Task) = .empty,
futex_waiters: std.ArrayList(*Task) = .empty,
timers: TimerQueue = .empty,
timer_seq: u64 = 0,
/// All tasks not yet destroyed, in creation order. Used for reports and cleanup.
live: std.ArrayList(*Task) = .empty,
groups: std.ArrayList(*GroupState) = .empty,
stack_pool: std.ArrayList(fiber.Stack) = .empty,
next_task_id: u32 = 1,
next_proc_id: u32 = 1,
current: ?*Task = null,
sched_ctx: fiber.Context = undefined,
failure: ?Failure = null,

/// The world whose scheduler is running on this thread, for `norn.unsupported` and for the
/// fiber entry point.
pub threadlocal var active: ?*World = null;

const Failure = struct {
    task: u32,
    host: u16,
    err: []const u8,
};

const Leak = struct { count: usize = 0, bytes: usize = 0 };

const ClockBase = struct {
    real: i96,
    awake: i96,
    boot: i96,
};

const Host = struct {
    world: *World,
    index: u16,
    name: []const u8,
    /// Program-visible randomness. Separate from the scheduling stream, so a program that
    /// draws more random bytes does not shift the schedule.
    prng: Prng,
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    stderr_mutex: Io.Mutex = .init,
    stderr_writer: Io.File.Writer,
    disk: Disk,
    cwd: *Disk.Node,
    /// Open files and directories; fd = index + `first_fd`. The lowest free slot is
    /// reused, as POSIX requires, so fd numbers are deterministic.
    fds: std.ArrayList(?Fd) = .empty,
    /// Futex word bumped whenever something changes for this host's sockets. Tasks whose
    /// network op would block wait on it.
    net_word: u32 = 0,
    /// False between `crash` and `restart`.
    up: bool = true,
    skew: Skew = .{},
    /// Owner of each entry of `fds`: a process id, or 0 for none (the scenario, `spawn`).
    fd_proc: std.ArrayList(u32) = .empty,
    /// The process started by `spawnMain`, while it runs.
    main: ?*Process = null,
    /// Exit code of the last `main` that returned.
    exit_code: ?u8 = null,
    /// What the last `main` that returned left allocated in `init.gpa`, for the report.
    leaked: Leak = .{},

    pub fn io(h: *Host) Io {
        return .{ .userdata = h, .vtable = &vtable };
    }
};

const Task = struct {
    id: u32,
    host: *Host,
    kind: Kind,
    state: State = .runnable,
    ctx: fiber.Context = undefined,
    stack: ?fiber.Stack = null,

    start: Start,
    context: []u8,
    context_align: Alignment,
    result: []u8,
    result_align: Alignment,

    /// The task waiting in `await` for this one (futures only).
    awaiter: ?*Task = null,
    group: ?*GroupState = null,

    wait: Wait = .none,
    wait_cancelable: bool = false,
    futex_addr: usize = 0,
    wake_reason: WakeReason = .notified,
    timer_gen: u32 = 0,

    cancel_requested: bool = false,
    /// A cancelation was delivered (`error.Canceled` returned) and not re-armed by
    /// `recancel`. While set, no further cancelation point fires.
    cancel_acked: bool = false,
    /// Set when a cancel reached this task while it was blocked in `Group.await`. The
    /// task stays blocked until the members drain, so the last member's wake is the only
    /// one; this flag tells `groupAwait` to report `error.Canceled` afterwards.
    group_cancel_delivered: bool = false,
    /// The group this task is blocked awaiting, so a cancel can reach its members.
    awaiting_group: ?*GroupState = null,
    protection: Io.CancelProtection = .unblocked,
    /// The process this task belongs to (inherited from the task that created it), or 0.
    proc: u32 = 0,

    const Kind = enum { future, group, root };
    const Start = union(enum) {
        with_result: *const fn (context: *const anyopaque, result: *anyopaque) void,
        no_result: *const fn (context: *const anyopaque) void,
    };
    const State = enum { runnable, running, blocked, done };
    const Wait = enum { none, futex, await, group, sleep, disk, net };
    const WakeReason = enum { notified, timeout, canceled };
};

const GroupState = struct {
    members: std.ArrayList(*Task) = .empty,
    /// Task blocked in `groupAwait` / `groupCancel`.
    awaiter: ?*Task = null,
    group: *Io.Group,
};

const Timer = struct {
    deadline: u64,
    seq: u64,
    task: *Task,
    gen: u32,

    fn order(_: void, a: Timer, b: Timer) std.math.Order {
        return switch (std.math.order(a.deadline, b.deadline)) {
            .eq => std.math.order(a.seq, b.seq),
            else => |o| o,
        };
    }
};
const TimerQueue = std.PriorityQueue(Timer, void, Timer.order);

// ---------------------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------------------

pub fn init(gpa: Allocator, config: Config) InitError!*World {
    if (config.hosts.len > std.math.maxInt(u16)) return error.TooManyHosts;
    for (config.hosts, 0..) |a, i| for (config.hosts[0..i]) |b| {
        if (std.mem.eql(u8, a, b)) return error.DuplicateHost;
    };

    const w = try gpa.create(World);
    errdefer gpa.destroy(w);
    const seed_value = if (config.seed == 0) default_seed else config.seed;
    var setup: Prng = .init(seed_value);
    // Seeded clock origins: code that assumes t=0, or a particular epoch, gets caught.
    const year_ns: i96 = 365 * 24 * std.time.ns_per_hour;
    const y2020_ns: i96 = 1_577_836_800 * std.time.ns_per_s;
    const awake: i96 = @intCast(setup.below(1 << 44));
    w.* = .{
        .gpa = gpa,
        .config = config,
        .seed_value = seed_value,
        .sched_prng = .init(setup.next()),
        .fault_prng = undefined,
        .disk_faults = .{},
        .drawn = .{ .disk = .{}, .net = .{} },
        .net = undefined,
        .trace = .init(config.trace, 0),
        .clock_base = .{
            .real = y2020_ns + @as(i96, @intCast(setup.below(@intCast(10 * year_ns)))),
            .awake = awake,
            .boot = awake + @as(i96, @intCast(setup.below(1 << 40))),
        },
        .hosts = try gpa.alloc(Host, config.hosts.len),
    };
    for (w.hosts, config.hosts, 0..) |*h, name, i| {
        h.* = .{
            .world = w,
            .index = @intCast(i),
            .name = name,
            .prng = .init(setup.next()),
            .stderr_writer = undefined,
            .disk = .init(gpa, w.clock_base.real),
            .cwd = undefined,
        };
        h.cwd = h.disk.root;
        h.stderr_writer = .initStreaming(.stderr(), h.io(), &.{});
    }
    // Drawn after everything above, so adding faults did not change M1 trace hashes.
    w.fault_prng = .init(setup.next());
    if (config.faults == .swarm) w.disk_faults = .draw(&setup);
    const net_seed = setup.next();
    var net_faults: Net.Faults = if (config.faults == .swarm) .draw(&setup) else .{};
    maskFaults(config.fault_kinds, &w.disk_faults, &net_faults);
    w.net = try .init(gpa, config.hosts.len, net_seed, net_faults);
    w.drawn = .{ .disk = w.disk_faults, .net = net_faults };
    // Last draw from `setup`, so worlds without skew replay exactly as before.
    if (config.clock_skew) for (w.hosts) |*h| {
        h.skew = .draw(&setup);
    };
    if (config.trace_out != null) w.trace.sink = .{ .context = w, .emit = emitEvent };
    return w;
}

pub fn deinit(w: *World) void {
    const gpa = w.gpa;
    for (w.live.items) |t| w.freeTask(t);
    w.live.deinit(gpa);
    for (w.groups.items) |g| {
        g.members.deinit(gpa);
        gpa.destroy(g);
    }
    w.groups.deinit(gpa);
    for (w.stack_pool.items) |s| s.free();
    w.stack_pool.deinit(gpa);
    w.runnable.deinit(gpa);
    w.futex_waiters.deinit(gpa);
    w.timers.deinit(gpa);
    for (w.hosts) |*h| {
        h.stdout.deinit(gpa);
        h.stderr.deinit(gpa);
        h.disk.deinit();
        h.fds.deinit(gpa);
        h.fd_proc.deinit(gpa);
        if (h.main) |p| p.destroy(gpa);
    }
    gpa.free(w.hosts);
    w.net.deinit();
    w.net_fired.deinit(gpa);
    gpa.destroy(w);
}

/// The `std.Io` for a host. Give this to the code under test. Asserts the host exists.
pub fn io(w: *World, host: []const u8) Io {
    return (w.hostByName(host) orelse std.debug.panic("norn: unknown host \"{s}\"", .{host})).io();
}

/// Starts `f(args...)` as a task on `host`. If it returns an error, the run fails with
/// `error.TaskFailed`.
pub fn spawn(w: *World, host: []const u8, comptime f: anytype, args: anytype) SpawnError!void {
    const h = w.hostByName(host) orelse return error.UnknownHost;
    if (!h.up) return error.HostDown;
    const Args = @TypeOf(args);
    const Wrapper = struct {
        fn start(context: *const anyopaque) void {
            const a: *const Args = @ptrCast(@alignCast(context));
            const ret = @call(.auto, f, a.*);
            switch (@typeInfo(@TypeOf(ret))) {
                .error_union => if (ret) |_| {} else |err| active.?.fail(@errorName(err)),
                .error_set => active.?.fail(@errorName(ret)),
                else => {},
            }
        }
    };
    _ = try w.createTask(h, .root, std.mem.asBytes(&args), .of(Args), 0, .@"1", .{ .no_result = Wrapper.start });
}

/// Power loss on `host`: its tasks stop where they are, its open handles are gone, and
/// its disk keeps only what the crash model lets survive (see `Disk.zig`). The host stays
/// down until `restart`. Its disk can still be inspected through `io(host)` meanwhile.
pub fn crash(w: *World, host: []const u8) CrashError!void {
    assert(w.current == null); // called from the scenario, not from a task
    const h = w.hostByName(host) orelse return error.UnknownHost;
    if (!h.up) return error.HostDown;
    w.killTasks(h, null, null);
    h.fds.clearRetainingCapacity();
    h.fd_proc.clearRetainingCapacity();
    // The process dies with the host and leaves no exit code.
    if (h.main) |p| {
        h.main = null;
        p.destroy(w.gpa);
    }
    w.net.crashHost(h.index);
    h.disk.crash(&w.fault_prng);
    h.cwd = h.disk.root;
    h.stderr_mutex = .init;
    h.up = false;
    w.trace.record(.{ .step = w.step, .time = w.vt, .host = h.index, .task = 0, .kind = .crash, .arg = 0 });
}

/// Brings a crashed host back and starts `f(args...)` on it, on the disk the crash left.
pub fn restart(w: *World, host: []const u8, comptime f: anytype, args: anytype) RestartError!void {
    const h = w.hostByName(host) orelse return error.UnknownHost;
    if (h.up) return error.HostUp;
    h.up = true;
    w.net.restartHost(h.index);
    w.trace.record(.{ .step = w.step, .time = w.vt, .host = h.index, .task = 0, .kind = .restart, .arg = 0 });
    w.spawn(host, f, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownHost, error.HostDown => unreachable,
    };
}

/// Starts an unchanged `main` as the process of `host`, like start.zig would: `main` may
/// take nothing, `std.process.Init.Minimal` or `std.process.Init`, and return void, !void,
/// noreturn, u8 or !u8. norn builds `init` from `opts`, with the host's `Io`, and a `gpa`
/// and `arena` whose memory is freed when the process ends. Tasks, files and sockets the
/// process creates belong to it. When `main` returns, they are stopped and closed, and
/// the exit code goes into the trace and `exitCode`. Called from the scenario.
pub fn spawnMain(w: *World, host: []const u8, comptime main: anytype, opts: MainOptions) SpawnMainError!void {
    const h = w.hostByName(host) orelse return error.UnknownHost;
    if (!h.up) return error.HostDown;
    if (h.main != null) return error.MainRunning;
    const MainArgs = struct { p: *Process };
    const Wrapper = struct {
        fn start(context: *const anyopaque) void {
            const a: *const MainArgs = @ptrCast(@alignCast(context));
            const world = active.?;
            const code = callMain(world, a.p, main);
            world.exitProcess(code);
        }
    };
    const p = try Process.create(w.gpa, w.next_proc_id, h.name, opts);
    errdefer p.destroy(w.gpa);
    const args: MainArgs = .{ .p = p };
    const t = try w.createTask(h, .root, std.mem.asBytes(&args), .of(MainArgs), 0, .@"1", .{ .no_result = Wrapper.start });
    t.proc = p.id;
    p.task = t.id;
    p.io = h.io();
    w.next_proc_id += 1;
    h.main = p;
    h.exit_code = null;
}

/// Brings a crashed host back and starts `main` on it, on the disk the crash left.
pub fn restartMain(w: *World, host: []const u8, comptime main: anytype, opts: MainOptions) RestartError!void {
    const h = w.hostByName(host) orelse return error.UnknownHost;
    if (h.up) return error.HostUp;
    h.up = true;
    w.net.restartHost(h.index);
    w.trace.record(.{ .step = w.step, .time = w.vt, .host = h.index, .task = 0, .kind = .restart, .arg = 0 });
    w.spawnMain(host, main, opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownHost, error.HostDown, error.MainRunning => unreachable,
    };
}

/// The exit code of the last `main` that returned on `host`. Null while it runs, after a
/// crash, or if none was started. Asserts the host exists.
pub fn exitCode(w: *World, host: []const u8) ?u8 {
    const h = w.hostByName(host) orelse std.debug.panic("norn: unknown host \"{s}\"", .{host});
    return h.exit_code;
}

/// Cuts every host in `a` off from every host in `b`, both ways. Packets between them are
/// held and retransmitted; connections time out after `Net.give_up_ns`.
pub fn partition(w: *World, a: []const []const u8, b: []const []const u8) PartitionError!void {
    for (a) |x| {
        const ha = w.hostByName(x) orelse return error.UnknownHost;
        for (b) |y| {
            const hb = w.hostByName(y) orelse return error.UnknownHost;
            w.net.cut(ha.index, hb.index);
        }
    }
    w.trace.record(.{ .step = w.step, .time = w.vt, .host = 0, .task = 0, .kind = .partition, .arg = w.net.cuts.items.len });
}

/// Removes the cuts `partition` made between every host in `a` and every host in `b`,
/// both ways. Other cuts, swarm weather and every fault stay, so a nemesis can end one
/// partition without ending the faults the way `heal` does.
pub fn unpartition(w: *World, a: []const []const u8, b: []const []const u8) PartitionError!void {
    for (a) |x| {
        const ha = w.hostByName(x) orelse return error.UnknownHost;
        for (b) |y| {
            const hb = w.hostByName(y) orelse return error.UnknownHost;
            w.net.uncut(ha.index, hb.index);
        }
    }
    w.trace.record(.{ .step = w.step, .time = w.vt, .host = 0, .task = 0, .kind = .unpartition, .arg = w.net.cuts.items.len });
}

/// Removes every partition and turns every fault off (disk and network), for the rest of
/// the run: what is left to check is liveness.
pub fn heal(w: *World) void {
    w.net.heal();
    w.disk_faults = .{};
    w.trace.record(.{ .step = w.step, .time = w.vt, .host = 0, .task = 0, .kind = .heal, .arg = 0 });
}

/// Runs the world for `d` of virtual time.
pub fn runFor(w: *World, d: Duration) RunError!void {
    const limit = w.vt +| durationNs(d);
    switch (try w.drive(limit, null)) {
        .quiescent, .reached_limit => try w.advanceTo(limit),
        .cond_true => unreachable,
    }
}

/// Runs until `cond` is true. `cond` is a function taking no arguments or `*World`.
/// Fails with `error.Deadlock` if nothing can happen any more and `cond` is still false.
pub fn runUntil(w: *World, cond: anytype, timeout: Duration) RunError!void {
    const Cond = struct {
        fn check(world: *World) bool {
            const F = @TypeOf(cond);
            return switch (@typeInfo(F).@"fn".param_types.len) {
                0 => cond(),
                1 => cond(world),
                else => @compileError("runUntil: cond must take no arguments or *World"),
            };
        }
    };
    const limit = w.vt +| durationNs(timeout);
    switch (try w.drive(limit, Cond.check)) {
        .cond_true => {},
        .quiescent => return error.Deadlock,
        .reached_limit => {
            try w.advanceTo(limit);
            return error.Timeout;
        },
    }
}

/// Virtual time since the world started.
pub fn now(w: *World) Timestamp {
    return .fromNanoseconds(w.vt);
}

pub fn seed(w: *World) u64 {
    return w.seed_value;
}

/// A `std.Options.logFn`. Inside a simulated task, the line goes to that task's host:
/// appended to its stderr (in std's default format, without colors), recorded in the
/// trace as a `log` event, and shown in `writeReport`. Anywhere else (the scenario, a
/// test outside any world), it goes to `std.log.defaultLog`. The root file has to install
/// it; under `zig build test` that is norn's test runner (`src/test_runner.zig`).
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const w = active orelse return std.log.defaultLog(level, scope, format, args);
    const t = w.current orelse return std.log.defaultLog(level, scope, format, args);
    const h = t.host;
    const prefix = comptime level.asText() ++ (if (scope == .default) ": " else "(" ++ @tagName(scope) ++ "): ");
    const start_len = h.stderr.items.len;
    var aw: Io.Writer.Allocating = .fromArrayList(w.gpa, &h.stderr);
    aw.writer.print(prefix ++ format ++ "\n", args) catch @panic("norn: out of memory");
    h.stderr = aw.toArrayList();
    const hash = std.hash.Wyhash.hash(2, h.stderr.items[start_len..]);
    w.record(t, .log, @as(u64, @backingInt(level)) << 56 | (hash & ((1 << 56) - 1)));
}

/// Hash of everything that happened so far. Same seed, same program: same hash.
pub fn traceHash(w: *World) u64 {
    return w.trace.hash();
}

/// Writes what the world was doing: seed, step, time, the failure if any, every task
/// that is not finished and what it waits for, and the trace tail.
pub fn writeReport(w: *World, out: *Io.Writer) Io.Writer.Error!void {
    try out.print("seed 0x{x:0>16}, step {d}, t={f} virtual\n", .{ w.seed_value, w.step, ns(w.vt) });
    if (w.failure) |f| try out.print("task {d} on host {s} failed: error.{s}\n", .{
        f.task, w.hosts[f.host].name, f.err,
    });
    if (w.config.faults == .swarm) try w.writeFaultMix(out);
    if (w.config.clock_skew) for (w.hosts) |*h| {
        h.skew.applySteps(w.vt);
        try out.print("  clock {s}: real {d}ms off, {d}ppm, steps so far {d}ms\n", .{
            h.name,
            @divTrunc(h.skew.real_offset, std.time.ns_per_ms),
            h.skew.ppm,
            @divTrunc(h.skew.step_sum, std.time.ns_per_ms),
        });
    };
    for (w.hosts) |*h| if (!h.up) try out.print("  host {s} is down (crashed)\n", .{h.name});
    for (w.net.cuts.items) |c| try out.print("  partition: {s} <-/-> {s}\n", .{ w.hosts[c.a].name, w.hosts[c.b].name });
    for (w.live.items) |t| {
        if (t.state == .done) continue;
        try out.print("  task {d} ({t}) on {s}: {t}", .{ t.id, t.kind, t.host.name, t.state });
        if (t.state == .blocked) try out.print(", waiting: {t}", .{t.wait});
        try out.writeByte('\n');
    }
    for (w.hosts) |*h| if (h.leaked.count > 0) try out.print("  main on {s} leaked {d} allocation(s), {d} bytes\n", .{
        h.name, h.leaked.count, h.leaked.bytes,
    });
    for (w.hosts) |*h| try writeTail(out, h.name, h.stderr.items);
    var buf: [Trace.ring_len]Trace.Event = undefined;
    const events = w.trace.tail(&buf);
    if (events.len > 0) {
        try out.print("last {d} of {d} events:\n", .{ events.len, w.trace.count });
        for (events) |e| {
            try out.writeAll("  ");
            try w.writeEvent(e, out);
        }
    }
}

/// The last lines a host wrote to stderr: its logs (through `norn.logFn`) and errors.
fn writeTail(out: *Io.Writer, host: []const u8, text: []const u8) Io.Writer.Error!void {
    const max_lines = 12;
    if (text.len == 0) return;
    var start = text.len;
    var lines: usize = 0;
    // Skip a final newline, then walk back over `max_lines` lines.
    if (text[start - 1] == '\n') start -= 1;
    while (start > 0 and lines < max_lines) {
        start -= 1;
        if (text[start] == '\n') lines += 1;
    }
    if (lines == max_lines) start += 1;
    const cut = text[start..];
    try out.print("  stderr of {s}{s}:\n", .{ host, if (start > 0) " (last lines)" else "" });
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, cut, "\n"), '\n');
    while (it.next()) |line| try out.print("    | {s}\n", .{line});
}

fn maskFaults(keep: FaultKinds, disk: *DiskFaults, network: *Net.Faults) void {
    inline for (@typeInfo(FaultKind).@"enum".field_names) |name| {
        if (!keep.contains(@field(FaultKind, name))) {
            if (comptime std.mem.startsWith(u8, name, "disk_")) {
                const f = &@field(disk, name["disk_".len..]);
                f.* = if (comptime std.mem.eql(u8, name, "disk_slow")) 1 else 0;
            } else {
                const f = &@field(network, name["net_".len..]);
                f.* = if (@TypeOf(f.*) == bool) false else 0;
            }
        }
    }
}

/// The fault kinds in this world's mix: drawn by the seed and allowed by `fault_kinds`.
pub fn activeFaults(w: *const World) FaultKinds {
    var set: FaultKinds = .empty;
    inline for (@typeInfo(FaultKind).@"enum".field_names) |name| {
        const on = if (comptime std.mem.startsWith(u8, name, "disk_")) blk: {
            const v = @field(w.drawn.disk, name["disk_".len..]);
            break :blk if (comptime std.mem.eql(u8, name, "disk_slow")) v > 1 else v != 0;
        } else blk: {
            const v = @field(w.drawn.net, name["net_".len..]);
            break :blk if (@TypeOf(v) == bool) v else v != 0;
        };
        if (on) set.insert(@field(FaultKind, name));
    }
    return set;
}

/// The swarm fault mix this seed drew; rates are per 10_000 operations.
fn writeFaultMix(w: *World, out: *Io.Writer) Io.Writer.Error!void {
    try out.writeAll("  swarm faults:");
    var any = false;
    inline for (@typeInfo(DiskFaults.Kind).@"enum".field_names) |name| {
        const rate = @field(w.drawn.disk, name);
        if (rate != 0) {
            try out.print(" disk.{s}={d}", .{ name, rate });
            any = true;
        }
    }
    if (w.drawn.disk.slow > 1) {
        try out.print(" disk.slow=x{d}", .{w.drawn.disk.slow});
        any = true;
    }
    inline for (@typeInfo(Net.Faults.Kind).@"enum".field_names) |name| {
        const rate = @field(w.drawn.net, name);
        if (rate != 0) {
            try out.print(" net.{s}={d}", .{ name, rate });
            any = true;
        }
    }
    if (w.drawn.net.weather) {
        try out.writeAll(" net.weather");
        any = true;
    }
    if (!any) try out.writeAll(" none");
    try out.writeByte('\n');
}

fn emitEvent(context: *anyopaque, e: Trace.Event) void {
    const w: *World = @ptrCast(@alignCast(context));
    const out = w.config.trace_out.?;
    w.writeEvent(e, out) catch {
        w.trace.sink = null;
    };
}

/// One trace event as a line: step, virtual time, host, task, kind, decoded detail.
fn writeEvent(w: *const World, e: Trace.Event, out: *Io.Writer) Io.Writer.Error!void {
    const host = switch (e.kind) {
        .clock, .partition, .unpartition, .heal => "-",
        else => if (e.host < w.hosts.len) w.hosts[e.host].name else "?",
    };
    try out.print("{d:>8} t={f} {s}", .{ e.step, ns(e.time), host });
    if (e.task != 0) try out.print(" task={d}", .{e.task});
    try out.print(" {t}", .{e.kind});
    const Op = struct {
        fn name(comptime E: type, x: u64) []const u8 {
            const v = std.enums.fromInt(E, x) orelse return "?";
            return @tagName(v);
        }
    };
    switch (e.kind) {
        .spawn => try out.print(" {s}", .{Op.name(Task.Kind, e.arg)}),
        .block => try out.print(" on {s}", .{Op.name(Task.Wait, e.arg)}),
        .wake => try out.print(" {s}", .{Op.name(Task.WakeReason, e.arg)}),
        .output => try out.print(" hash=0x{x:0>16}", .{e.arg}),
        .fault => try out.print(" {s}", .{Op.name(DiskFaults.Kind, e.arg)}),
        .partition, .unpartition => try out.print(" cuts={d}", .{e.arg}),
        .leak => try out.print(" allocations={d} bytes={d}", .{ e.arg >> 40, e.arg & ((1 << 40) - 1) }),
        .log => try out.print(" {s} hash=0x{x:0>14}", .{ Op.name(std.log.Level, e.arg >> 56), e.arg & ((1 << 56) - 1) }),
        .disk => try out.print(" {s} ino={d}", .{ Op.name(DiskOp, e.arg >> 56), e.arg & ((1 << 56) - 1) }),
        .net => {
            const op = std.enums.fromInt(NetOp, e.arg >> 56) orelse return out.writeAll(" ?\n");
            const id: u32 = @truncate(e.arg >> 24);
            const n: u24 = @truncate(e.arg);
            try out.print(" {t}", .{op});
            switch (op) {
                .deliver, .read, .write => try out.print(" conn={d} bytes={d}", .{ id, n }),
                .connect, .accept, .close => try out.print(" conn={d}", .{id}),
                .shutdown => try out.print(" conn={d} how={s}", .{ id, Op.name(Io.net.ShutdownHow, n) }),
                .listen => try out.print(" port={d}", .{id}),
                .refused => try out.print(" port={d}", .{n}),
                .lookup => {},
                .bind => try out.print(" sock={d} port={d}", .{ id, n }),
                .send_to => try out.print(" sock={d} bytes={d}", .{ id, n }),
                .receive_from, .arrive => try out.print(" sock={d} bytes={d}", .{ id, n }),
                .drop => try out.print(" port={d} bytes={d}", .{ id, n }),
                .close_dgram => try out.print(" sock={d}", .{id}),
            }
        },
        .exit => try out.print(" code={d}", .{e.arg}),
        .run, .finish, .timer, .cancel, .clock, .crash, .restart, .heal => {},
    }
    try out.writeByte('\n');
}

// ---------------------------------------------------------------------------------------
// Panics
// ---------------------------------------------------------------------------------------

/// A panic in code under test ends the process: std prints the message and stack trace,
/// then calls `abort`, and the seed is lost. A panic handler would need the root file,
/// which under `zig build test` is std's test runner. `abort` raises SIGABRT first, so a
/// SIGABRT handler can say which seed was running, after std's own output, on any root.
/// It only reads the world and writes to fd 2: it changes nothing the simulation sees.
const PanicNote = struct {
    var installed: std.atomic.Value(bool) = .init(false);

    fn install() void {
        switch (builtin.os.tag) {
            .linux, .macos => {},
            else => return,
        }
        if (installed.swap(true, .monotonic)) return;
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = handle },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.ABRT, &act, null);
    }

    fn handle(_: std.posix.SIG) callconv(.c) void {
        // abort() goes on to the default action when this returns.
        const w = active orelse return;
        var buf: [512]u8 = undefined;
        var out: Io.Writer = .fixed(&buf);
        out.print("norn: the panic above happened in seed 0x{x:0>16}, step {d}, t={f} virtual", .{
            w.seed_value, w.step, ns(w.vt),
        }) catch {};
        if (w.current) |t| out.print(", task {d} on host {s}", .{ t.id, t.host.name }) catch {};
        out.print("\nnorn: replay it with NORN_SEED=0x{x:0>16} (norn.run) or --seed 0x{x:0>16} (sim runner)\n", .{
            w.seed_value, w.seed_value,
        }) catch {};
        const text = out.buffered();
        _ = std.posix.system.write(2, text.ptr, text.len);
    }
};

// ---------------------------------------------------------------------------------------
// Scheduler
// ---------------------------------------------------------------------------------------

const DriveResult = enum { cond_true, quiescent, reached_limit };

fn drive(w: *World, limit: u64, cond: ?*const fn (*World) bool) RunError!DriveResult {
    assert(w.current == null); // runFor/runUntil must not be called from a task
    PanicNote.install();
    const prev_active = active;
    active = w;
    defer active = prev_active;
    while (true) {
        if (w.failure != null) return error.TaskFailed;
        if (cond) |c| if (c(w)) return .cond_true;
        if (w.runnable.items.len > 0) {
            if (w.step >= w.config.max_steps) return error.StepLimitExceeded;
            const i = w.sched_prng.below(w.runnable.items.len);
            const t = w.runnable.swapRemove(@intCast(i));
            w.runTask(t);
            continue;
        }
        // Network weather alone does not count as something that can still happen.
        const live = minOpt(w.nextTimer(), w.net.nextTime(false)) orelse return .quiescent;
        const next = @min(live, w.net.nextTime(true) orelse live);
        if (next > limit) return .reached_limit;
        try w.advanceTo(next);
        w.fireTimers();
        w.fireNet();
    }
}

fn runTask(w: *World, t: *Task) void {
    assert(t.state == .runnable);
    w.step += 1;
    w.record(t, .run, 0);
    t.state = .running;
    w.current = t;
    fiber.switchTo(&w.sched_ctx, &t.ctx);
    w.current = null;
    if (t.state == .done) w.reap(t);
}

fn taskEntry() callconv(.c) noreturn {
    const w = active.?;
    const t = w.current.?;
    switch (t.start) {
        .with_result => |f| f(t.context.ptr, t.result.ptr),
        .no_result => |f| f(t.context.ptr),
    }
    w.finish(t);
    fiber.switchTo(&t.ctx, &w.sched_ctx);
    unreachable; // a finished task is never resumed
}

fn finish(w: *World, t: *Task) void {
    t.state = .done;
    w.record(t, .finish, 0);
    switch (t.kind) {
        .future => if (t.awaiter) |a| w.wake(a, .notified),
        .group => {
            const g = t.group.?;
            for (g.members.items, 0..) |m, i| if (m == t) {
                _ = g.members.orderedRemove(i);
                break;
            };
            if (g.members.items.len == 0) {
                const awaiter = g.awaiter;
                w.destroyGroup(g);
                if (awaiter) |a| w.wake(a, .notified);
            }
        },
        .root => {},
    }
}

/// Releases what a finished task no longer needs. Runs on the scheduler stack, since a
/// task cannot unmap the stack it is running on.
fn reap(w: *World, t: *Task) void {
    if (t.stack) |s| {
        w.stack_pool.append(w.gpa, s) catch s.free();
        t.stack = null;
    }
    // A future's result is read by `await`, which destroys it then.
    if (t.kind != .future) w.destroyTask(t);
}

/// Suspends the current task until something wakes it. Returns why it was woken.
fn block(w: *World, wait: Task.Wait, cancelable: bool, deadline: ?u64) Task.WakeReason {
    const t = w.current.?;
    t.state = .blocked;
    t.wait = wait;
    t.wait_cancelable = cancelable;
    if (deadline) |d| {
        w.timers.push(w.gpa, .{ .deadline = d, .seq = w.timer_seq, .task = t, .gen = t.timer_gen }) catch
            @panic("norn: out of memory");
        w.timer_seq += 1;
    }
    w.record(t, .block, @backingInt(wait));
    fiber.switchTo(&t.ctx, &w.sched_ctx);
    return t.wake_reason;
}

fn wake(w: *World, t: *Task, reason: Task.WakeReason) void {
    assert(t.state == .blocked);
    if (t.wait == .futex or t.wait == .net) {
        for (w.futex_waiters.items, 0..) |x, i| if (x == t) {
            _ = w.futex_waiters.orderedRemove(i);
            break;
        };
    }
    t.wait = .none;
    t.timer_gen +%= 1; // any pending timer for this wait is now stale
    t.wake_reason = reason;
    t.state = .runnable;
    w.runnable.append(w.gpa, t) catch @panic("norn: out of memory");
    w.record(t, .wake, @backingInt(reason));
}

/// A scheduling point: with some probability the current task goes back to the run queue
/// and another one (possibly the same) is picked. This is what explores interleavings
/// between tasks that never block.
fn maybeYield(w: *World) void {
    const t = w.current orelse return;
    if (!w.sched_prng.chance(1, 4)) return;
    t.state = .runnable;
    w.runnable.append(w.gpa, t) catch @panic("norn: out of memory");
    fiber.switchTo(&t.ctx, &w.sched_ctx);
}

fn nextTimer(w: *World) ?u64 {
    while (w.timers.peek()) |tm| {
        if (tm.gen == tm.task.timer_gen and tm.task.state == .blocked) return tm.deadline;
        _ = w.timers.pop(); // stale
    }
    return null;
}

fn fireTimers(w: *World) void {
    while (w.timers.peek()) |tm| {
        if (tm.deadline > w.vt) break;
        _ = w.timers.pop();
        if (tm.gen != tm.task.timer_gen or tm.task.state != .blocked) continue;
        w.record(tm.task, .timer, 0);
        w.wake(tm.task, .timeout);
    }
}

fn minOpt(a: ?u64, b: ?u64) ?u64 {
    if (a) |x| return if (b) |y| @min(x, y) else x;
    return b;
}

fn fireNet(w: *World) void {
    w.net_fired.clearRetainingCapacity();
    w.net.fire(w.vt, &w.net_fired);
    for (w.net_fired.items) |f| w.trace.record(.{
        .step = w.step,
        .time = w.vt,
        .host = f.host,
        .task = 0,
        .kind = .net,
        .arg = @as(u64, @backingInt(switch (f.kind) {
            .stream => NetOp.deliver,
            .datagram => NetOp.arrive,
            .datagram_dropped => NetOp.drop,
        })) << 56 | @as(u64, f.conn) << 24 | @min(f.bytes, 0xffffff),
    });
    w.netNotify();
}

/// Wakes every task waiting on the network of a host whose sockets changed.
fn netNotify(w: *World) void {
    for (w.hosts) |*h| if (w.net.takeDirty(h.index)) {
        h.net_word +%= 1;
        impl.futexWake(h, &h.net_word, std.math.maxInt(u32));
    };
}

fn advanceTo(w: *World, t: u64) RunError!void {
    if (t <= w.vt) return;
    if (t > durationNs(w.config.max_virtual_time)) return error.TimeLimitExceeded;
    w.vt = t;
    w.trace.record(.{ .step = w.step, .time = w.vt, .host = 0, .task = 0, .kind = .clock, .arg = 0 });
}

fn fail(w: *World, err: []const u8) void {
    const t = w.current.?;
    if (w.failure == null) w.failure = .{ .task = t.id, .host = t.host.index, .err = err };
}

fn record(w: *World, t: *const Task, kind: Trace.Kind, arg: u64) void {
    w.trace.record(.{ .step = w.step, .time = w.vt, .host = t.host.index, .task = t.id, .kind = kind, .arg = arg });
}

fn hostByName(w: *World, name: []const u8) ?*Host {
    for (w.hosts) |*h| if (std.mem.eql(u8, h.name, name)) return h;
    return null;
}

fn ns(x: u64) Duration {
    return .fromNanoseconds(x);
}

fn durationNs(d: Duration) u64 {
    return if (d.nanoseconds <= 0) 0 else std.math.lossyCast(u64, d.nanoseconds);
}

fn requireTask(w: *World, comptime op: []const u8) *Task {
    return w.current orelse std.debug.panic(
        "norn: std.Io." ++ op ++ " can block and must be called from a simulated task, " ++
            "not from the scenario (seed 0x{x:0>16})",
        .{w.seed_value},
    );
}

// ---------------------------------------------------------------------------------------
// Tasks
// ---------------------------------------------------------------------------------------

fn createTask(
    w: *World,
    host: *Host,
    kind: Task.Kind,
    context: []const u8,
    context_align: Alignment,
    result_len: usize,
    result_align: Alignment,
    start: Task.Start,
) error{OutOfMemory}!*Task {
    const gpa = w.gpa;
    const t = try gpa.create(Task);
    errdefer gpa.destroy(t);
    const ctx_buf = try allocAligned(gpa, context.len, context_align);
    errdefer freeAligned(gpa, ctx_buf, context_align);
    @memcpy(ctx_buf[0..context.len], context);
    const res_buf = try allocAligned(gpa, result_len, result_align);
    errdefer freeAligned(gpa, res_buf, result_align);
    const stack = w.stack_pool.pop() orelse try fiber.Stack.alloc(w.config.stack_size);
    errdefer w.stack_pool.append(gpa, stack) catch stack.free();
    try w.live.ensureUnusedCapacity(gpa, 1);
    try w.runnable.ensureUnusedCapacity(gpa, 1);

    t.* = .{
        .id = w.next_task_id,
        .host = host,
        .kind = kind,
        .proc = if (w.current) |c| (if (c.host == host) c.proc else 0) else 0,
        .stack = stack,
        .ctx = fiber.initContext(stack, taskEntry),
        .start = start,
        .context = ctx_buf,
        .context_align = context_align,
        .result = res_buf,
        .result_align = result_align,
    };
    w.next_task_id += 1;
    w.live.appendAssumeCapacity(t);
    w.runnable.appendAssumeCapacity(t);
    w.record(t, .spawn, @backingInt(kind));
    return t;
}

fn destroyTask(w: *World, t: *Task) void {
    for (w.live.items, 0..) |x, i| if (x == t) {
        _ = w.live.orderedRemove(i);
        break;
    };
    // Stale timers are dropped lazily, but they must not outlive the task they point to.
    var i = w.timers.items.len;
    while (i > 0) {
        i -= 1;
        if (w.timers.items[i].task == t) _ = w.timers.popIndex(i);
    }
    w.freeTask(t);
}

/// Stops every task of `h` (of process `proc` only, if given; never `keep`) where it is.
/// Their stacks are dropped without unwinding, as a power loss or a process exit would;
/// nothing they hold is released except by the caller.
fn killTasks(w: *World, h: *Host, proc: ?u32, keep: ?*Task) void {
    const Match = struct {
        fn of(t: *const Task, host: *Host, p: ?u32, k: ?*Task) bool {
            if (t.host != host or t == k) return false;
            return if (p) |x| t.proc == x else true;
        }
    };
    var gi = w.groups.items.len;
    while (gi > 0) {
        gi -= 1;
        const g = w.groups.items[gi];
        if (Match.of(g.members.items[0], h, proc, keep)) w.destroyGroup(g);
    }
    var i = w.live.items.len;
    while (i > 0) {
        i -= 1;
        const t = w.live.items[i];
        if (!Match.of(t, h, proc, keep)) continue;
        if (t.awaiter) |a| if (a.host != h)
            std.debug.panic("norn: a task on host {s} awaits a task on crashed host {s}", .{ a.host.name, h.name });
        for (w.runnable.items, 0..) |x, j| if (x == t) {
            _ = w.runnable.orderedRemove(j);
            break;
        };
        for (w.futex_waiters.items, 0..) |x, j| if (x == t) {
            _ = w.futex_waiters.orderedRemove(j);
            break;
        };
        w.destroyTask(t);
    }
}

fn freeTask(w: *World, t: *Task) void {
    if (t.stack) |s| s.free();
    freeAligned(w.gpa, t.context, t.context_align);
    freeAligned(w.gpa, t.result, t.result_align);
    w.gpa.destroy(t);
}

fn allocAligned(gpa: Allocator, len: usize, alignment: Alignment) error{OutOfMemory}![]u8 {
    const n = @max(len, 1);
    const ptr = gpa.rawAlloc(n, alignment, @returnAddress()) orelse return error.OutOfMemory;
    return ptr[0..n];
}

fn freeAligned(gpa: Allocator, buf: []u8, alignment: Alignment) void {
    gpa.rawFree(buf, alignment, @returnAddress());
}

fn destroyGroup(w: *World, g: *GroupState) void {
    g.group.token.store(null, .release);
    for (w.groups.items, 0..) |x, i| if (x == g) {
        _ = w.groups.orderedRemove(i);
        break;
    };
    g.members.deinit(w.gpa);
    w.gpa.destroy(g);
}

// ---------------------------------------------------------------------------------------
// Processes (spawnMain)
// ---------------------------------------------------------------------------------------

/// What start.zig would give `main`, built by norn, and everything that dies with it.
const Process = struct {
    id: u32,
    /// Id of the task running `main`.
    task: u32 = 0,
    on_error: MainOptions.OnError,
    io: Io = undefined,
    on_leak: MainOptions.OnLeak,
    /// `init.gpa`: what is still here when `main` returns is a leak.
    mem: ProcessMemory,
    /// Everything norn allocates for the process (arena, argv, environment). Freed with
    /// it, never reported.
    sys: ProcessMemory,
    arena: std.heap.ArenaAllocator,
    argv: std.process.Args.Vector,
    block: std.process.Environ.Block,
    environ_map: std.process.Environ.Map,

    fn create(gpa: Allocator, id: u32, host_name: []const u8, opts: MainOptions) error{OutOfMemory}!*Process {
        if (std.process.Args.Vector != []const [*:0]const u8 or std.process.Environ.Block != std.process.Environ.PosixBlock)
            @compileError("norn: spawnMain builds a POSIX argv and environment block");
        const p = try gpa.create(Process);
        p.* = .{
            .id = id,
            .on_error = opts.on_error,
            .on_leak = opts.on_leak,
            .mem = .{ .backing = gpa },
            .sys = .{ .backing = gpa },
            .arena = undefined,
            .argv = &.{},
            .block = .empty,
            .environ_map = undefined,
        };
        errdefer p.destroy(gpa);
        const a = p.sys.allocator();
        p.arena = .init(a);
        p.environ_map = .init(a);
        const names: []const []const u8 = if (opts.args.len == 0) &.{host_name} else opts.args;
        const argv = try a.alloc([*:0]const u8, names.len);
        for (names, argv) |n, *x| x.* = try a.dupeSentinel(u8, n, 0);
        p.argv = argv;
        for (opts.env) |e| try p.environ_map.put(e.name, e.value);
        // The raw block and `environ_map` hold the same variables, as after start.zig.
        p.block = try p.environ_map.createPosixBlock(a, .{});
        return p;
    }

    /// Frees everything the process allocated, arena and leaks included, like an OS
    /// reclaiming a dead process.
    fn destroy(p: *Process, gpa: Allocator) void {
        p.mem.deinit();
        p.sys.deinit();
        gpa.destroy(p);
    }
};

/// `init.gpa` of a process: forwards to the world's allocator and remembers every live
/// block, so that a process that exits or crashes leaks nothing into the next seed. The
/// map is keyed by address, but only to find blocks again; no decision depends on it.
const ProcessMemory = struct {
    backing: Allocator,
    live: std.AutoArrayHashMapUnmanaged(usize, Block) = .empty,

    const Block = struct { len: usize, alignment: Alignment };

    fn allocator(m: *ProcessMemory) Allocator {
        return .{ .ptr = m, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn deinit(m: *ProcessMemory) void {
        for (m.live.keys(), m.live.values()) |addr, b| {
            const ptr: [*]u8 = @ptrFromInt(addr);
            m.backing.rawFree(ptr[0..b.len], b.alignment, @returnAddress());
        }
        m.live.deinit(m.backing);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const m: *ProcessMemory = @ptrCast(@alignCast(ctx));
        m.live.ensureUnusedCapacity(m.backing, 1) catch return null;
        const ptr = m.backing.rawAlloc(len, alignment, ra) orelse return null;
        m.live.putAssumeCapacity(@intFromPtr(ptr), .{ .len = len, .alignment = alignment });
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        const m: *ProcessMemory = @ptrCast(@alignCast(ctx));
        if (!m.backing.rawResize(memory, alignment, new_len, ra)) return false;
        m.live.getPtr(@intFromPtr(memory.ptr)).?.len = new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const m: *ProcessMemory = @ptrCast(@alignCast(ctx));
        m.live.ensureUnusedCapacity(m.backing, 1) catch return null;
        const ptr = m.backing.rawRemap(memory, alignment, new_len, ra) orelse return null;
        _ = m.live.swapRemove(@intFromPtr(memory.ptr));
        m.live.putAssumeCapacity(@intFromPtr(ptr), .{ .len = new_len, .alignment = alignment });
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
        const m: *ProcessMemory = @ptrCast(@alignCast(ctx));
        assert(m.live.swapRemove(@intFromPtr(memory.ptr)));
        m.backing.rawFree(memory, alignment, ra);
    }
};

/// Calls `main` in the form it declares, as start.zig's `callMain` does, and turns its
/// result into an exit code as `wrapMain` does.
fn callMain(w: *World, p: *Process, comptime main: anytype) u8 {
    const F = @typeInfo(@TypeOf(main)).@"fn";
    const R = F.return_type.?;
    const Call = struct {
        fn invoke(proc: *Process) R {
            const minimal: std.process.Init.Minimal = .{
                .args = .{ .vector = proc.argv },
                .environ = .{ .block = proc.block },
            };
            if (F.param_types.len == 0) return main();
            if (F.param_types.len != 1) @compileError("norn: main takes at most one parameter");
            if (F.param_types[0].? == std.process.Init.Minimal) return main(minimal);
            if (F.param_types[0].? != std.process.Init) @compileError("norn: main takes std.process.Init or std.process.Init.Minimal");
            return main(.{
                .minimal = minimal,
                .arena = &proc.arena,
                .gpa = proc.mem.allocator(),
                .io = proc.io,
                .environ_map = &proc.environ_map,
                .preopens = .empty,
            });
        }
    };
    const bad_ret = "norn: main must return void, !void, noreturn, u8 or !u8";
    switch (R) {
        noreturn => Call.invoke(p),
        void => {
            Call.invoke(p);
            return 0;
        },
        u8 => return Call.invoke(p),
        else => {},
    }
    const info = @typeInfo(R);
    if (info != .error_union) @compileError(bad_ret);
    switch (info.error_union.payload) {
        void => {
            Call.invoke(p) catch |err| return w.mainError(p, @errorName(err));
            return 0;
        },
        u8 => return Call.invoke(p) catch |err| w.mainError(p, @errorName(err)),
        noreturn => {
            Call.invoke(p) catch |err| return w.mainError(p, @errorName(err));
            unreachable;
        },
        else => @compileError(bad_ret),
    }
}

/// Like `DebugAllocator` after start.zig's `main` returns, but in numbers only: addresses
/// would differ between runs.
fn checkLeaks(w: *World, t: *Task, p: *Process) void {
    var leak: Leak = .{};
    for (p.mem.live.values()) |b| {
        leak.count += 1;
        leak.bytes += b.len;
    }
    t.host.leaked = leak;
    if (leak.count == 0) return;
    w.record(t, .leak, @as(u64, @min(leak.count, (1 << 24) - 1)) << 40 | @min(leak.bytes, (1 << 40) - 1));
    switch (p.on_leak) {
        .fail => w.fail("MemoryLeak"),
        .warn => std.debug.print("norn: main on host {s} leaked {d} allocation(s), {d} bytes (seed 0x{x:0>16})\n", .{
            t.host.name, leak.count, leak.bytes, w.seed_value,
        }),
        .ignore => {},
    }
}

fn mainError(w: *World, p: *Process, name: []const u8) u8 {
    switch (p.on_error) {
        .fail => w.fail(name),
        .exit => {
            // What start.zig's default log function prints before exiting with 1.
            const h = w.current.?.host;
            const start_len = h.stderr.items.len;
            appendAll(w.gpa, &h.stderr, "error: ");
            appendAll(w.gpa, &h.stderr, name);
            appendAll(w.gpa, &h.stderr, "\n");
            var hasher: std.hash.Wyhash = .init(2);
            hasher.update(h.stderr.items[start_len..]);
            w.record(w.current.?, .output, hasher.final());
        },
    }
    return 1;
}

/// The end of the current task's process: its other tasks stop, its handles close, its
/// memory is freed, and the exit code is recorded. Runs on the `main` task, which then
/// finishes normally.
fn exitProcess(w: *World, code: u8) void {
    const t = w.current.?;
    const h = t.host;
    const p = h.main.?;
    assert(p.task == t.id);
    w.killTasks(h, p.id, t);
    for (h.fds.items, h.fd_proc.items, 0..) |slot, owner, i| {
        const x = slot orelse continue;
        if (owner != p.id) continue;
        const fd: Io.File.Handle = @intCast(i + first_fd);
        switch (x) {
            .file => |f| recordDisk(h, .close, f.node),
            .listener => |l| w.net.closeListener(l, w.vt),
            .stream => |e| {
                recordNet(h, .close, e.conn.id, 0);
                w.net.close(e, w.vt);
            },
            .dgram => |d| {
                recordNet(h, .close_dgram, d.id, 0);
                w.net.closeDgram(d);
            },
        }
        closeFd(h, fd);
    }
    w.netNotify();
    // A killed task may have held the stderr lock. Only safe to reset with nobody left.
    for (w.live.items) |x| {
        if (x.host == h and x != t) break;
    } else h.stderr_mutex = .init;
    h.exit_code = code;
    w.record(t, .exit, code);
    w.checkLeaks(t, p);
    h.main = null;
    p.destroy(w.gpa);
}

// ---------------------------------------------------------------------------------------
// Cancelation
// ---------------------------------------------------------------------------------------

fn requestCancel(w: *World, t: *Task) void {
    if (t.cancel_requested or t.state == .done) return;
    t.cancel_requested = true;
    w.record(t, .cancel, 0);
    if (t.state == .blocked and t.wait_cancelable and deliverable(t)) {
        if (t.wait == .group) {
            // Waking the awaiter here would race with the last member finishing, which
            // wakes it too. Deliver in place: cancel the members and keep waiting.
            t.cancel_acked = true;
            t.group_cancel_delivered = true;
            t.wait_cancelable = false;
            for (t.awaiting_group.?.members.items) |m| w.requestCancel(m);
        } else w.wake(t, .canceled);
    }
}

fn deliverable(t: *const Task) bool {
    return t.cancel_requested and !t.cancel_acked and t.protection == .unblocked;
}

/// A cancelation point. Returns true (and marks the request delivered) if the task must
/// return `error.Canceled` now.
fn takeCancel(t: *Task) bool {
    if (!deliverable(t)) return false;
    t.cancel_acked = true;
    return true;
}

// ---------------------------------------------------------------------------------------
// Clock
// ---------------------------------------------------------------------------------------

fn clockBase(w: *const World, clock: Io.Clock) i96 {
    return switch (clock) {
        .real => w.clock_base.real,
        .awake => w.clock_base.awake,
        .boot => w.clock_base.boot,
        // CPU time: the virtual time the process has existed. There is no CPU model.
        .cpu_process, .cpu_thread => 0,
    };
}

/// A host's clock error. All zero (a perfect clock) unless `Config.clock_skew` is set.
/// A host clock reads `base + offset + local(vt)`, plus the steps so far for the real clock.
const Skew = struct {
    /// Hosts did not boot together, and their real clocks disagree.
    mono_offset: i64 = 0,
    real_offset: i64 = 0,
    /// The host's clocks run at (1e6 + ppm) / 1e6 of true (virtual) time.
    ppm: i32 = 0,
    /// The real clock is stepped every `step_every` virtual ns; 0 means never.
    step_every: u64 = 0,
    step_seed: u64 = 0,
    /// Steps applied so far. The step schedule is a pure function of virtual time, so
    /// applying it lazily, whenever the clock is read, gives the same readings.
    steps_done: u64 = 0,
    step_sum: i64 = 0,

    const max_ppm = 200;

    fn draw(p: *Prng) Skew {
        return .{
            .mono_offset = @intCast(p.below(1 << 40)),
            .real_offset = @as(i64, @intCast(p.below(2 * std.time.ns_per_s))) - std.time.ns_per_s,
            .ppm = @as(i32, @intCast(p.below(2 * max_ppm + 1))) - max_ppm,
            .step_every = (10 + p.below(51)) * std.time.ns_per_s,
            .step_seed = p.next(),
        };
    }

    /// Nanoseconds elapsed on this host's clocks after `vt` virtual ns.
    fn local(s: *const Skew, vt: u64) i128 {
        const v: i128 = vt;
        return v + @divFloor(v * s.ppm, 1_000_000);
    }

    /// The first virtual time at which `local` reaches `target`. `local` is monotonic, so
    /// this is exact: a sleep measured on the host's own clock never comes up short.
    fn vtAtLocal(s: *const Skew, vt_now: u64, target: i128) u64 {
        if (target <= s.local(vt_now)) return vt_now;
        const max: i128 = std.math.maxInt(u64);
        if (target >= max) return std.math.maxInt(u64);
        var v: i128 = @divFloor(target * 1_000_000 + 999_999 + s.ppm, 1_000_000 + s.ppm);
        v = std.math.clamp(v, vt_now, max);
        while (v < max and s.local(@intCast(v)) < target) v += 1;
        while (v > vt_now and s.local(@intCast(v - 1)) >= target) v -= 1;
        return @intCast(v);
    }

    /// Brings `step_sum` up to `vt`. Step sizes are up to 100ms either way.
    fn applySteps(s: *Skew, vt: u64) void {
        if (s.step_every == 0) return;
        while ((s.steps_done + 1) *| s.step_every <= vt) {
            s.steps_done += 1;
            var p: Prng = .init(s.step_seed ^ s.steps_done);
            s.step_sum += @as(i64, @intCast(p.below(200 * std.time.ns_per_ms + 1))) - 100 * std.time.ns_per_ms;
        }
    }

    fn offset(s: *const Skew, clock: Io.Clock) i128 {
        return switch (clock) {
            .real => @as(i128, s.real_offset) + s.step_sum,
            .awake, .boot => s.mono_offset,
            .cpu_process, .cpu_thread => 0,
        };
    }
};

fn clockNow(w: *const World, clock: Io.Clock) i96 {
    return w.clockBase(clock) + w.vt;
}

/// `clock` as `h` reads it. Equal to `clockNow` without clock skew.
fn hostNow(h: *Host, clock: Io.Clock) i96 {
    const w = h.world;
    // CPU clocks measure the process, not the host's oscillator.
    if (clock == .cpu_process or clock == .cpu_thread) return w.clockNow(clock);
    h.skew.applySteps(w.vt);
    return @intCast(w.clockBase(clock) + h.skew.offset(clock) + h.skew.local(w.vt));
}

/// Absolute virtual-time deadline for a timeout on `h`'s clocks, or null for `.none`.
/// A real-clock deadline is converted when the wait starts: a step during the wait does
/// not move it.
fn deadlineOf(h: *Host, timeout: Io.Timeout) ?u64 {
    const w = h.world;
    const s = &h.skew;
    return switch (timeout) {
        .none => null,
        .duration => |d| s.vtAtLocal(w.vt, s.local(w.vt) + durationNs(d.raw)),
        .deadline => |d| blk: {
            if (d.clock == .cpu_process or d.clock == .cpu_thread) {
                const rel = d.raw.nanoseconds - w.clockBase(d.clock);
                break :blk if (rel <= w.vt) w.vt else std.math.lossyCast(u64, rel);
            }
            s.applySteps(w.vt);
            break :blk s.vtAtLocal(w.vt, d.raw.nanoseconds - w.clockBase(d.clock) - s.offset(d.clock));
        },
    };
}

// ---------------------------------------------------------------------------------------
// Disk: handles, latency, faults
// ---------------------------------------------------------------------------------------

/// Chances are per 10_000 operations. All zero unless `faults = .swarm`.
const DiskFaults = struct {
    write_error: u32 = 0,
    short_write: u32 = 0,
    read_error: u32 = 0,
    short_read: u32 = 0,
    bit_flip: u32 = 0,
    sync_error: u32 = 0,
    no_space: u32 = 0,
    /// Latency multiplier.
    slow: u32 = 1,

    const Kind = enum(u8) { write_error, short_write, read_error, short_read, bit_flip, sync_error, no_space };

    /// Swarm: each fault is on for about half the seeds, at its own rate.
    fn draw(p: *Prng) DiskFaults {
        var f: DiskFaults = .{};
        inline for (@typeInfo(Kind).@"enum".field_names) |name| {
            if (p.chance(1, 2)) @field(f, name) = @intCast(1 + p.below(200));
        }
        if (p.chance(1, 3)) f.slow = @intCast(2 + p.below(19));
        return f;
    }
};

const first_fd = 3;

/// What a host fd refers to.
const Fd = union(enum) {
    file: Handle,
    listener: *Net.Listener,
    stream: *Net.Endpoint,
    dgram: *Net.DgramSocket,
};

const Handle = struct {
    node: *Disk.Node,
    read: bool,
    write: bool,
    /// Offset for streaming reads and writes.
    pos: u64 = 0,
    lock: Io.File.Lock = .none,
};

const DiskOp = enum(u8) { open, create, mkdir, close, read, write, sync, rename, unlink, rmdir, link, truncate, lock, unlock };

fn badHandle(h: *Host, fd: Io.File.Handle) noreturn {
    std.debug.panic("norn: handle {d} is not open on host {s} (closed twice, or used after close?), seed 0x{x:0>16}", .{
        fd, h.name, h.world.seed_value,
    });
}

fn fdOf(h: *Host, fd: Io.File.Handle) *Fd {
    if (fd >= first_fd) {
        const i: usize = @intCast(fd - first_fd);
        if (i < h.fds.items.len) if (h.fds.items[i]) |*x| return x;
    }
    badHandle(h, fd);
}

fn handleOf(h: *Host, fd: Io.File.Handle) *Handle {
    return switch (fdOf(h, fd).*) {
        .file => |*x| x,
        else => std.debug.panic("norn: handle {d} on host {s} is a socket, used as a file or directory", .{ fd, h.name }),
    };
}

fn openFile(h: *Host, x: Handle) Io.File.Handle {
    return openFd(h, .{ .file = x });
}

fn openFd(h: *Host, x: Fd) Io.File.Handle {
    const owner: u32 = if (h.world.current) |t| (if (t.host == h) t.proc else 0) else 0;
    for (h.fds.items, h.fd_proc.items, 0..) |*slot, *proc, i| if (slot.* == null) {
        slot.* = x;
        proc.* = owner;
        return @intCast(i + first_fd);
    };
    h.fds.append(h.world.gpa, x) catch @panic("norn: out of memory");
    h.fd_proc.append(h.world.gpa, owner) catch @panic("norn: out of memory");
    return @intCast(h.fds.items.len - 1 + first_fd);
}

fn closeFd(h: *Host, fd: Io.File.Handle) void {
    if (fdOf(h, fd).* == .file) releaseLock(h, fd);
    h.fds.items[@intCast(fd - first_fd)] = null;
}

/// The node a `Dir` handle refers to. It may be a file; path lookups then fail with
/// `error.NotDir`.
fn dirNode(h: *Host, dir: Io.Dir) *Disk.Node {
    if (dir.handle == std.posix.AT.FDCWD) return h.cwd;
    return handleOf(h, dir.handle).node;
}

fn fsNow(h: *Host) i96 {
    return hostNow(h, .real);
}

/// Start of a file system op: a cancelation point, when called from a task.
fn fsEnter(h: *Host) Io.Cancelable!void {
    if (h.world.current) |t| if (takeCancel(t)) return error.Canceled;
}

fn recordDisk(h: *Host, op: DiskOp, node: *const Disk.Node) void {
    const w = h.world;
    w.trace.record(.{
        .step = w.step,
        .time = w.vt,
        .host = h.index,
        .task = if (w.current) |t| t.id else 0,
        .kind = .disk,
        .arg = @as(u64, @backingInt(op)) << 56 | node.ino,
    });
}

const Latency = enum { none, data, meta, sync };

/// Time the current task spends in a disk op. Changes are applied before it and fsync
/// takes effect after it, so a crash in the middle sees the change pending, not durable.
/// The scenario itself never waits.
fn diskWait(w: *World, latency: Latency) void {
    if (w.current == null) return;
    const base: u64, const span: u64 = switch (latency) {
        .none => return w.maybeYield(),
        .data => .{ 0, 20 * std.time.ns_per_us },
        .meta => .{ 0, 50 * std.time.ns_per_us },
        .sync => .{ 100 * std.time.ns_per_us, 2 * std.time.ns_per_ms },
    };
    const d = (base + w.sched_prng.below(span + 1)) * w.disk_faults.slow;
    if (d == 0) return w.maybeYield();
    _ = w.block(.disk, false, w.vt + d);
}

/// Draws whether a fault fires now. Never fires for the scenario's own calls.
fn diskFault(w: *World, comptime kind: DiskFaults.Kind) bool {
    const rate = @field(w.disk_faults, @tagName(kind));
    if (rate == 0) return false;
    const t = w.current orelse return false;
    if (!w.fault_prng.chance(rate, 10_000)) return false;
    w.record(t, .fault, @backingInt(kind));
    return true;
}

fn statOf(n: *const Disk.Node) Io.File.Stat {
    return .{
        .inode = n.ino,
        .nlink = switch (n.kind) {
            .file => std.math.lossyCast(Io.File.NLink, n.nlink),
            .dir => 2,
        },
        .size = switch (n.kind) {
            .file => n.data.items.len,
            .dir => 4096,
        },
        .permissions = n.permissions,
        .kind = kindOf(n),
        .atime = .{ .nanoseconds = n.atime },
        .mtime = .{ .nanoseconds = n.mtime },
        .ctime = .{ .nanoseconds = n.ctime },
        .block_size = 4096,
    };
}

fn kindOf(n: *const Disk.Node) Io.File.Kind {
    return switch (n.kind) {
        .file => .file,
        .dir => .directory,
    };
}

const stdio_stat: Io.File.Stat = .{
    .inode = 0,
    .nlink = 1,
    .size = 0,
    .permissions = .default_file,
    .kind = .character_device,
    .atime = null,
    .mtime = .zero,
    .ctime = .zero,
    .block_size = 4096,
};

/// flock. Converting a held lock releases it first, as Linux does.
fn lockFd(h: *Host, fd: Io.File.Handle, mode: Io.File.Lock, nonblocking: bool) (Io.Cancelable || error{WouldBlock})!void {
    if (handleOf(h, fd).lock == mode) return;
    releaseLock(h, fd);
    if (mode == .none) return;
    while (true) {
        // Re-read after every wait: the fd table may have grown and moved.
        const x = handleOf(h, fd);
        const n = x.node;
        const free = !n.lock_exclusive and (mode == .shared or n.lock_shared == 0);
        if (free) {
            switch (mode) {
                .shared => n.lock_shared += 1,
                .exclusive => n.lock_exclusive = true,
                .none => unreachable,
            }
            x.lock = mode;
            recordDisk(h, .lock, n);
            return;
        }
        if (nonblocking) return error.WouldBlock;
        try impl.futexWait(h, &n.lock_word, n.lock_word, .none);
    }
}

fn releaseLock(h: *Host, fd: Io.File.Handle) void {
    const x = handleOf(h, fd);
    const n = x.node;
    switch (x.lock) {
        .none => return,
        .shared => n.lock_shared -= 1,
        .exclusive => n.lock_exclusive = false,
    }
    x.lock = .none;
    n.lock_word +%= 1;
    recordDisk(h, .unlock, n);
    impl.futexWake(h, &n.lock_word, std.math.maxInt(u32));
}

/// Writes `header`, then `data` with its last slice repeated `splat` times, stopping after
/// `limit` bytes. Each slice is its own log entry, so a crash can tear between them.
fn writeGather(h: *Host, n: *Disk.Node, offset: u64, header: []const u8, data: []const []const u8, splat: usize, limit: usize) usize {
    const t_now = fsNow(h);
    var done: usize = 0;
    const Put = struct {
        fn f(hh: *Host, node: *Disk.Node, off: u64, bytes: []const u8, left: usize, t: i96) usize {
            const k = @min(bytes.len, left);
            hh.disk.write(node, off, bytes[0..k], t);
            return k;
        }
    };
    done += Put.f(h, n, offset, header, limit, t_now);
    if (data.len > 0) {
        for (data[0 .. data.len - 1]) |d| done += Put.f(h, n, offset + done, d, limit - done, t_now);
        for (0..splat) |_| done += Put.f(h, n, offset + done, data[data.len - 1], limit - done, t_now);
    }
    return done;
}

fn gatherLen(header: []const u8, data: []const []const u8, splat: usize) usize {
    var total = header.len;
    if (data.len > 0) {
        for (data[0 .. data.len - 1]) |d| total += d.len;
        total += data[data.len - 1].len * splat;
    }
    return total;
}

/// A write through a handle, at `offset`. Faults decide errors and short writes.
fn fileWrite(h: *Host, x: *Handle, offset: u64, header: []const u8, data: []const []const u8, splat: usize) error{ NotOpenForWriting, InputOutput, NoSpaceLeft }!usize {
    const w = h.world;
    if (!x.write) return error.NotOpenForWriting;
    if (diskFault(w, .write_error)) return error.InputOutput;
    if (diskFault(w, .no_space)) return error.NoSpaceLeft;
    const total = gatherLen(header, data, splat);
    const limit = if (total > 1 and diskFault(w, .short_write)) 1 + w.fault_prng.below(total - 1) else total;
    const n = writeGather(h, x.node, offset, header, data, splat, @intCast(limit));
    recordDisk(h, .write, x.node);
    return n;
}

/// A read through a handle, at `offset`. Faults decide errors, short reads, bit flips.
fn fileRead(h: *Host, x: *Handle, offset: u64, data: []const []u8) error{ NotOpenForReading, IsDir, InputOutput }!usize {
    const w = h.world;
    if (x.node.kind == .dir) return error.IsDir;
    if (!x.read) return error.NotOpenForReading;
    if (diskFault(w, .read_error)) return error.InputOutput;
    const content = x.node.data.items;
    const start: usize = @intCast(@min(offset, content.len));
    var avail = content.len - start;
    var want: usize = 0;
    for (data) |d| want += d.len;
    if (@min(want, avail) > 1 and diskFault(w, .short_read)) avail = 1 + w.fault_prng.below(@min(want, avail) - 1);
    var done: usize = 0;
    for (data) |d| {
        const k = @min(d.len, avail - done);
        @memcpy(d[0..k], content[start + done ..][0..k]);
        done += k;
        if (k < d.len) break;
    }
    if (done > 0 and diskFault(w, .bit_flip)) {
        // Corrupt the copy, not the disk: a transient read error.
        var bit = w.fault_prng.below(done * 8);
        for (data) |d| {
            if (bit < d.len * 8) {
                d[@intCast(bit / 8)] ^= @as(u8, 1) << @intCast(bit % 8);
                break;
            }
            bit -= d.len * 8;
        }
    }
    recordDisk(h, .read, x.node);
    return done;
}

// ---------------------------------------------------------------------------------------
// Network: waiting, trace
// ---------------------------------------------------------------------------------------

const NetOp = enum(u8) { deliver, read, write, listen, connect, accept, close, shutdown, refused, lookup, bind, send_to, receive_from, arrive, drop, close_dgram };

fn recordNet(h: *Host, op: NetOp, conn: u32, n: usize) void {
    const w = h.world;
    w.trace.record(.{
        .step = w.step,
        .time = w.vt,
        .host = h.index,
        .task = if (w.current) |t| t.id else 0,
        .kind = .net,
        .arg = @as(u64, @backingInt(op)) << 56 | @as(u64, conn) << 24 | @min(n, 0xffffff),
    });
}

/// Blocks until something changes for `h`'s sockets, i.e. `h.net_word` is no longer
/// `word`, or the deadline passes. A cancelation point.
fn waitNet(w: *World, h: *Host, word: u32, deadline: ?u64) error{ Canceled, Timeout }!void {
    const t = w.requireTask("a network operation that would block");
    if (takeCancel(t)) return error.Canceled;
    if (h.net_word != word) return;
    if (deadline) |d| if (d <= w.vt) return error.Timeout;
    t.futex_addr = @intFromPtr(&h.net_word);
    w.futex_waiters.append(w.gpa, t) catch @panic("norn: out of memory");
    switch (w.block(.net, true, deadline)) {
        .notified => {},
        .timeout => return error.Timeout,
        .canceled => {
            t.cancel_acked = true;
            return error.Canceled;
        },
    }
}

/// Sleeps the current task for `d` virtual nanoseconds (network latency). Cancelable.
fn netSleep(w: *World, d: u64) Io.Cancelable!void {
    const t = w.requireTask("a network operation");
    if (takeCancel(t)) return error.Canceled;
    switch (w.block(.net, true, w.vt + d)) {
        .timeout => {},
        .notified => unreachable,
        .canceled => {
            t.cancel_acked = true;
            return error.Canceled;
        },
    }
}

fn streamOf(h: *Host, fd: Io.net.Socket.Handle) ?*Net.Endpoint {
    return switch (fdOf(h, fd).*) {
        .stream => |e| e,
        else => null,
    };
}

// ---------------------------------------------------------------------------------------
// std.Io vtable
// ---------------------------------------------------------------------------------------

fn hostOf(userdata: ?*anyopaque) *Host {
    return @ptrCast(@alignCast(userdata.?));
}

const is_stdio = struct {
    fn file(f: Io.File) bool {
        return f.handle == 0 or f.handle == 1 or f.handle == 2;
    }
};

const impl = struct {
    pub fn crashHandler(userdata: ?*anyopaque) void {
        const w = hostOf(userdata).world;
        std.debug.print("norn: crash at seed 0x{x:0>16}, step {d}, t={f} virtual\n", .{ w.seed_value, w.step, ns(w.vt) });
    }

    pub fn async(
        userdata: ?*anyopaque,
        result: []u8,
        result_alignment: Alignment,
        context: []const u8,
        context_alignment: Alignment,
        start: *const fn (*const anyopaque, *anyopaque) void,
    ) ?*Io.AnyFuture {
        return concurrent(userdata, result.len, result_alignment, context, context_alignment, start) catch {
            start(context.ptr, result.ptr);
            return null;
        };
    }

    pub fn concurrent(
        userdata: ?*anyopaque,
        result_len: usize,
        result_alignment: Alignment,
        context: []const u8,
        context_alignment: Alignment,
        start: *const fn (*const anyopaque, *anyopaque) void,
    ) Io.ConcurrentError!*Io.AnyFuture {
        const h = hostOf(userdata);
        const w = h.world;
        const t = w.createTask(h, .future, context, context_alignment, result_len, result_alignment, .{ .with_result = start }) catch
            return error.ConcurrencyUnavailable;
        w.maybeYield();
        return @ptrCast(t);
    }

    pub fn await(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, result_alignment: Alignment) void {
        _ = result_alignment;
        const w = hostOf(userdata).world;
        const t: *Task = @ptrCast(@alignCast(any_future));
        if (t.state != .done) {
            const cur = w.requireTask("await");
            assert(t.awaiter == null);
            t.awaiter = cur;
            assert(w.block(.await, false, null) == .notified);
        }
        @memcpy(result, t.result[0..result.len]);
        w.destroyTask(t);
    }

    pub fn cancel(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, result_alignment: Alignment) void {
        const w = hostOf(userdata).world;
        w.requestCancel(@ptrCast(@alignCast(any_future)));
        await(userdata, any_future, result, result_alignment);
    }

    pub fn groupAsync(
        userdata: ?*anyopaque,
        group: *Io.Group,
        context: []const u8,
        context_alignment: Alignment,
        start: *const fn (*const anyopaque) void,
    ) void {
        groupConcurrent(userdata, group, context, context_alignment, start) catch start(context.ptr);
    }

    pub fn groupConcurrent(
        userdata: ?*anyopaque,
        group: *Io.Group,
        context: []const u8,
        context_alignment: Alignment,
        start: *const fn (*const anyopaque) void,
    ) Io.ConcurrentError!void {
        const h = hostOf(userdata);
        const w = h.world;
        const gpa = w.gpa;
        const g: *GroupState = if (group.token.load(.acquire)) |tok| @ptrCast(@alignCast(tok)) else blk: {
            const g = gpa.create(GroupState) catch return error.ConcurrencyUnavailable;
            g.* = .{ .group = group };
            w.groups.append(gpa, g) catch {
                gpa.destroy(g);
                return error.ConcurrencyUnavailable;
            };
            group.token.store(g, .release);
            break :blk g;
        };
        g.members.ensureUnusedCapacity(gpa, 1) catch return error.ConcurrencyUnavailable;
        const t = w.createTask(h, .group, context, context_alignment, 0, .@"1", .{ .no_result = start }) catch {
            if (g.members.items.len == 0) w.destroyGroup(g);
            return error.ConcurrencyUnavailable;
        };
        t.group = g;
        g.members.appendAssumeCapacity(t);
        w.maybeYield();
    }

    pub fn groupAwait(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) Io.Cancelable!void {
        _ = group;
        const w = hostOf(userdata).world;
        const g: *GroupState = @ptrCast(@alignCast(token));
        const cur = w.requireTask("Group.await");
        assert(g.awaiter == null);
        g.awaiter = cur;
        // `g` is freed by the last member's `finish`, before this task resumes.
        if (takeCancel(cur)) {
            for (g.members.items) |m| w.requestCancel(m);
            assert(w.block(.group, false, null) == .notified);
            return error.Canceled;
        }
        cur.awaiting_group = g;
        assert(w.block(.group, true, null) == .notified);
        cur.awaiting_group = null;
        if (cur.group_cancel_delivered) {
            cur.group_cancel_delivered = false;
            return error.Canceled;
        }
    }

    pub fn groupCancel(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
        _ = group;
        const w = hostOf(userdata).world;
        const g: *GroupState = @ptrCast(@alignCast(token));
        const cur = w.requireTask("Group.cancel");
        assert(g.awaiter == null);
        g.awaiter = cur;
        for (g.members.items) |m| w.requestCancel(m);
        assert(w.block(.group, false, null) == .notified);
    }

    pub fn recancel(userdata: ?*anyopaque) void {
        const t = hostOf(userdata).world.requireTask("recancel");
        assert(t.cancel_acked); // recancel without a delivered cancelation
        t.cancel_acked = false;
    }

    pub fn swapCancelProtection(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
        const t = hostOf(userdata).world.current orelse return .unblocked;
        defer t.protection = new;
        return t.protection;
    }

    pub fn checkCancel(userdata: ?*anyopaque) Io.Cancelable!void {
        const w = hostOf(userdata).world;
        const t = w.current orelse return;
        if (takeCancel(t)) return error.Canceled;
        w.maybeYield();
    }

    pub fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
        const h = hostOf(userdata);
        const w = h.world;
        const t = w.requireTask("futexWait");
        if (takeCancel(t)) return error.Canceled;
        if (@atomicLoad(u32, ptr, .acquire) != expected) return;
        const deadline = deadlineOf(h, timeout);
        if (deadline) |d| if (d <= w.vt) return; // already timed out
        t.futex_addr = @intFromPtr(ptr);
        w.futex_waiters.append(w.gpa, t) catch @panic("norn: out of memory");
        switch (w.block(.futex, true, deadline)) {
            .notified, .timeout => {},
            .canceled => {
                t.cancel_acked = true;
                return error.Canceled;
            },
        }
    }

    pub fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
        const w = hostOf(userdata).world;
        const t = w.requireTask("futexWaitUncancelable");
        if (@atomicLoad(u32, ptr, .acquire) != expected) return;
        t.futex_addr = @intFromPtr(ptr);
        w.futex_waiters.append(w.gpa, t) catch @panic("norn: out of memory");
        _ = w.block(.futex, false, null);
    }

    pub fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
        const w = hostOf(userdata).world;
        const addr = @intFromPtr(ptr);
        var woken: u32 = 0;
        while (woken < max_waiters) : (woken += 1) {
            // Which waiter wakes is a scheduling choice. Waiters are kept in arrival order,
            // so the candidates and the choice depend only on the seed, never on addresses.
            var n: usize = 0;
            for (w.futex_waiters.items) |t| n += @intFromBool(t.futex_addr == addr);
            if (n == 0) break;
            var pick = w.sched_prng.below(n);
            for (w.futex_waiters.items) |t| if (t.futex_addr == addr) {
                if (pick == 0) {
                    w.wake(t, .notified);
                    break;
                }
                pick -= 1;
            };
        }
        w.maybeYield();
    }

    pub fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const h = hostOf(userdata);
        const w = h.world;
        if (w.current) |t| if (takeCancel(t)) return error.Canceled;
        while (true) {
            const word = h.net_word;
            if (tryOperate(h, operation)) |r| return r;
            w.waitNet(h, word, null) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => unreachable,
            };
        }
    }

    /// Runs an operation if it can complete now; null if it would block (only network
    /// operations do). Never yields before returning null, so a waiter cannot miss the
    /// change it waits for.
    fn tryOperate(h: *Host, operation: Io.Operation) ?Io.Operation.Result {
        const w = h.world;
        switch (operation) {
            .file_write_streaming => |op| {
                if (!is_stdio.file(op.file)) {
                    const x = handleOf(h, op.file.handle);
                    const n = fileWrite(h, x, x.pos, op.header, op.data, op.splat) catch |err|
                        return .{ .file_write_streaming = err };
                    x.pos += n;
                    w.diskWait(.data);
                    return .{ .file_write_streaming = n };
                }
                const out = switch (op.file.handle) {
                    1 => &h.stdout,
                    2 => &h.stderr,
                    else => return .{ .file_write_streaming = error.NotOpenForWriting }, // stdin
                };
                var hasher: std.hash.Wyhash = .init(@intCast(op.file.handle));
                const start_len = out.items.len;
                appendAll(w.gpa, out, op.header);
                if (op.data.len > 0) {
                    for (op.data[0 .. op.data.len - 1]) |d| appendAll(w.gpa, out, d);
                    for (0..op.splat) |_| appendAll(w.gpa, out, op.data[op.data.len - 1]);
                }
                const written = out.items[start_len..];
                hasher.update(written);
                if (w.current) |t| w.record(t, .output, hasher.final());
                w.maybeYield();
                return .{ .file_write_streaming = written.len };
            },
            .file_read_streaming => |op| {
                if (is_stdio.file(op.file)) {
                    if (op.file.handle != 0) return .{ .file_read_streaming = error.NotOpenForReading };
                    return .{ .file_read_streaming = error.EndOfStream };
                }
                const x = handleOf(h, op.file.handle);
                const n = fileRead(h, x, x.pos, op.data) catch |err|
                    return .{ .file_read_streaming = err };
                x.pos += n;
                w.diskWait(.data);
                var want: usize = 0;
                for (op.data) |d| want += d.len;
                if (n == 0 and want > 0) return .{ .file_read_streaming = error.EndOfStream };
                return .{ .file_read_streaming = n };
            },
            .net_read => |op| {
                if (op.control.len > 0) root.unsupported("operate(.net_read) with control data");
                const e = switch (fdOf(h, op.socket_handle).*) {
                    .stream => |e| e,
                    else => return .{ .net_read = error.SocketUnconnected },
                };
                const n = (w.net.read(e, op.data) catch |err| return .{ .net_read = err }) orelse return null;
                recordNet(h, .read, e.conn.id, n);
                w.netNotify();
                w.maybeYield();
                return .{ .net_read = .{ .data_len = n } };
            },
            .net_write => |op| {
                if (op.control.len > 0) root.unsupported("operate(.net_write) with control data");
                const e = switch (fdOf(h, op.socket_handle).*) {
                    .stream => |e| e,
                    else => return .{ .net_write = error.SocketUnconnected },
                };
                const n = (w.net.write(e, w.vt, op.header, op.data, op.splat) catch |err| return .{ .net_write = err }) orelse return null;
                recordNet(h, .write, e.conn.id, n);
                w.netNotify();
                w.maybeYield();
                return .{ .net_write = n };
            },
            .device_io_control => root.unsupported("operate(.device_io_control)"),
            .net_receive => |op| return .{ .net_receive = netReceive(h, op) orelse return null },
            .net_send => |op| {
                const r = netSend(h, op);
                w.netNotify();
                w.maybeYield();
                return .{ .net_send = r };
            },
        }
    }

    fn netReceive(h: *Host, op: Io.Operation.NetReceive) ?Io.Operation.NetReceive.Result {
        const w = h.world;
        if (op.flags.oob or op.flags.trunc) root.unsupported("operate(.net_receive) with oob or trunc flags");
        const d = switch (fdOf(h, op.socket_handle).*) {
            .dgram => |d| d,
            else => return .{ error.SocketUnconnected, 0 },
        };
        if (op.message_buffer.len == 0) return .{ null, 0 };
        var count: usize = 0;
        var used: usize = 0;
        while (count < op.message_buffer.len) {
            // A datagram is never split across messages; one that does not fit is
            // truncated only when it is the first, as recvmsg does.
            const next = if (d.queue.items.len > 0) d.queue.items[0] else break;
            const room = op.data_buffer.len - used;
            if (count > 0 and next.bytes.len > room) break;
            const g = w.net.receiveFrom(d, op.flags.peek).?;
            defer if (!op.flags.peek) w.gpa.free(g.bytes);
            const k = @min(g.bytes.len, room);
            const m = &op.message_buffer[count];
            @memcpy(op.data_buffer[used..][0..k], g.bytes[0..k]);
            m.from = .{ .ip4 = g.from };
            m.data = op.data_buffer[used..][0..k];
            m.control = m.control[0..0];
            m.flags = .{ .eor = false, .trunc = k < g.bytes.len, .ctrunc = false, .oob = false, .errqueue = false };
            used += k;
            count += 1;
            recordNet(h, .receive_from, d.id, g.bytes.len);
            if (op.flags.peek) break;
        }
        if (count == 0) return null;
        w.maybeYield();
        return .{ null, count };
    }

    fn netSend(h: *Host, op: Io.Operation.NetSend) Io.Operation.NetSend.Result {
        const w = h.world;
        const d = switch (fdOf(h, op.socket_handle).*) {
            .dgram => |d| d,
            else => return .{ error.SocketUnconnected, 0 },
        };
        for (op.messages, 0..) |*m, i| {
            if (m.control.len > 0) root.unsupported("operate(.net_send) with control data");
            const to = switch (m.address.*) {
                .ip4 => |a| a,
                .ip6 => return .{ error.AddressFamilyUnsupported, i },
            };
            w.net.sendTo(d, w.vt, to, m.data_ptr[0..m.data_len]) catch |err| return .{ err, i };
            recordNet(h, .send_to, d.id, m.data_len);
        }
        return .{ null, op.messages.len };
    }

    pub fn batchAwaitAsync(userdata: ?*anyopaque, batch: *Io.Batch) Io.Cancelable!void {
        awaitBatch(hostOf(userdata), batch, null) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => unreachable,
        };
    }

    pub fn batchAwaitConcurrent(userdata: ?*anyopaque, batch: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
        const h = hostOf(userdata);
        return awaitBatch(h, batch, deadlineOf(h, timeout));
    }

    /// Operations that would block stay on the `submitted` list until they can complete;
    /// norn never uses `pending`, so `batchCancel` has nothing left to stop and
    /// `batch.userdata` stays null.
    fn awaitBatch(h: *Host, batch: *Io.Batch, deadline: ?u64) error{ Canceled, Timeout }!void {
        const w = h.world;
        if (w.current) |t| if (takeCancel(t)) return error.Canceled;
        while (true) {
            const word = h.net_word;
            var completed = false;
            var prev: Io.Operation.OptionalIndex = .none;
            var index = batch.submitted.head;
            while (index != .none) {
                const storage = &batch.storage[index.toIndex()];
                const next = storage.submission.node.next;
                if (tryOperate(h, storage.submission.operation)) |result| {
                    completed = true;
                    // Unlink from `submitted`.
                    switch (prev) {
                        .none => batch.submitted.head = next,
                        else => |p| batch.storage[p.toIndex()].submission.node.next = next,
                    }
                    if (batch.submitted.tail == index) batch.submitted.tail = prev;
                    // Append to `completed`.
                    storage.* = .{ .completion = .{ .node = .{ .next = .none }, .result = result } };
                    switch (batch.completed.tail) {
                        .none => batch.completed.head = index,
                        else => |tl| batch.storage[tl.toIndex()].completion.node.next = index,
                    }
                    batch.completed.tail = index;
                } else prev = index;
                index = next;
            }
            if (completed or batch.submitted.head == .none) return;
            try w.waitNet(h, word, deadline);
        }
    }

    pub fn batchCancel(userdata: ?*anyopaque, batch: *Io.Batch) void {
        _ = userdata;
        // std already moved `submitted` back to `unused`, and norn keeps nothing pending.
        assert(batch.pending.head == .none);
    }

    pub fn lockStderr(userdata: ?*anyopaque, terminal_mode: ?Io.Terminal.Mode) Io.Cancelable!Io.LockedStderr {
        const h = hostOf(userdata);
        h.stderr_mutex.lockUncancelable(h.io());
        return .{ .file_writer = &h.stderr_writer, .terminal_mode = terminal_mode orelse .no_color };
    }

    pub fn tryLockStderr(userdata: ?*anyopaque, terminal_mode: ?Io.Terminal.Mode) Io.Cancelable!?Io.LockedStderr {
        const h = hostOf(userdata);
        if (!h.stderr_mutex.tryLock()) return null;
        return .{ .file_writer = &h.stderr_writer, .terminal_mode = terminal_mode orelse .no_color };
    }

    pub fn unlockStderr(userdata: ?*anyopaque) void {
        const h = hostOf(userdata);
        const fw = &h.stderr_writer;
        if (fw.err == null) fw.interface.flush() catch {};
        if (fw.err) |err| {
            if (err == error.Canceled) if (h.world.current) |t| {
                t.cancel_acked = false;
            };
            fw.err = null;
        }
        fw.interface.end = 0;
        fw.interface.buffer = &.{};
        h.stderr_mutex.unlock(h.io());
    }

    pub fn progressParentFile(userdata: ?*anyopaque) std.Progress.ParentFileError!Io.File {
        _ = userdata;
        return error.EnvironmentVariableMissing;
    }

    pub fn now(userdata: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
        return .fromNanoseconds(hostNow(hostOf(userdata), clock));
    }

    pub fn clockResolution(userdata: ?*anyopaque, clock: Io.Clock) Io.Clock.ResolutionError!Io.Duration {
        _ = userdata;
        _ = clock;
        return .fromNanoseconds(1);
    }

    pub fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
        const h = hostOf(userdata);
        const w = h.world;
        const t = w.requireTask("sleep");
        if (takeCancel(t)) return error.Canceled;
        const deadline = deadlineOf(h, timeout);
        if (deadline) |d| if (d <= w.vt) {
            w.maybeYield();
            return;
        };
        switch (w.block(.sleep, true, deadline)) {
            .timeout => {},
            .notified => unreachable,
            .canceled => {
                t.cancel_acked = true;
                return error.Canceled;
            },
        }
    }

    pub fn random(userdata: ?*anyopaque, buffer: []u8) void {
        hostOf(userdata).prng.fill(buffer);
    }

    pub fn randomSecure(userdata: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
        const h = hostOf(userdata);
        if (h.world.current) |t| if (takeCancel(t)) return error.Canceled;
        h.prng.fill(buffer);
    }

    pub fn fileIsTty(userdata: ?*anyopaque, file: Io.File) Io.Cancelable!bool {
        if (!is_stdio.file(file)) _ = handleOf(hostOf(userdata), file.handle);
        return false;
    }

    pub fn fileEnableAnsiEscapeCodes(userdata: ?*anyopaque, file: Io.File) Io.File.EnableAnsiEscapeCodesError!void {
        if (!is_stdio.file(file)) _ = handleOf(hostOf(userdata), file.handle);
        return error.NotTerminalDevice;
    }

    pub fn fileSupportsAnsiEscapeCodes(userdata: ?*anyopaque, file: Io.File) Io.Cancelable!bool {
        if (!is_stdio.file(file)) _ = handleOf(hostOf(userdata), file.handle);
        return false;
    }

    // stdio is not seekable, as with a pipe; `File.Writer`/`File.Reader` then switch to
    // streaming mode.
    pub fn fileWritePositional(userdata: ?*anyopaque, file: Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) Io.File.WritePositionalError!usize {
        if (is_stdio.file(file)) return error.Unseekable;
        const h = hostOf(userdata);
        try fsEnter(h);
        const n = try fileWrite(h, handleOf(h, file.handle), offset, header, data, splat);
        h.world.diskWait(.data);
        return n;
    }

    pub fn fileReadPositional(userdata: ?*anyopaque, file: Io.File, data: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
        if (is_stdio.file(file)) return error.Unseekable;
        const h = hostOf(userdata);
        try fsEnter(h);
        const n = try fileRead(h, handleOf(h, file.handle), offset, data);
        h.world.diskWait(.data);
        return n;
    }

    pub fn fileSeekBy(userdata: ?*anyopaque, file: Io.File, relative_offset: i64) Io.File.SeekError!void {
        if (is_stdio.file(file)) return error.Unseekable;
        const x = handleOf(hostOf(userdata), file.handle);
        const pos = @as(i128, x.pos) + relative_offset;
        if (pos < 0) return error.Unseekable;
        x.pos = @intCast(pos);
    }

    pub fn fileSeekTo(userdata: ?*anyopaque, file: Io.File, absolute_offset: u64) Io.File.SeekError!void {
        if (is_stdio.file(file)) return error.Unseekable;
        handleOf(hostOf(userdata), file.handle).pos = absolute_offset;
    }

    // Copying between files goes through read + write, which is what std does when an
    // implementation has no sendfile.
    pub fn fileWriteFileStreaming(userdata: ?*anyopaque, file: Io.File, header: []const u8, reader: *Io.File.Reader, limit: Io.Limit) Io.File.Writer.WriteFileError!usize {
        _ = .{ userdata, file, header, reader, limit };
        return error.Unimplemented;
    }

    pub fn fileWriteFilePositional(userdata: ?*anyopaque, file: Io.File, header: []const u8, reader: *Io.File.Reader, limit: Io.Limit, offset: u64) Io.File.WriteFilePositionalError!usize {
        _ = .{ userdata, file, header, reader, limit, offset };
        return error.Unimplemented;
    }

    pub fn fileStat(userdata: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
        if (is_stdio.file(file)) return stdio_stat;
        const h = hostOf(userdata);
        try fsEnter(h);
        return statOf(handleOf(h, file.handle).node);
    }

    pub fn fileLength(userdata: ?*anyopaque, file: Io.File) Io.File.LengthError!u64 {
        if (is_stdio.file(file)) return error.Streaming;
        const h = hostOf(userdata);
        try fsEnter(h);
        return statOf(handleOf(h, file.handle).node).size;
    }

    pub fn fileClose(userdata: ?*anyopaque, files: []const Io.File) void {
        const h = hostOf(userdata);
        for (files) |f| {
            if (is_stdio.file(f)) continue;
            recordDisk(h, .close, handleOf(h, f.handle).node);
            closeFd(h, f.handle);
        }
    }

    pub fn fileSync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
        if (is_stdio.file(file)) return;
        const h = hostOf(userdata);
        const w = h.world;
        try fsEnter(h);
        const node = handleOf(h, file.handle).node;
        w.diskWait(.sync);
        if (diskFault(w, .sync_error)) {
            h.disk.dropPending(node);
            return error.InputOutput;
        }
        h.disk.sync(node);
        recordDisk(h, .sync, node);
    }

    pub fn fileSetLength(userdata: ?*anyopaque, file: Io.File, length: u64) Io.File.SetLengthError!void {
        if (is_stdio.file(file)) return error.NonResizable;
        const h = hostOf(userdata);
        try fsEnter(h);
        const x = handleOf(h, file.handle);
        if (x.node.kind == .dir) return error.NonResizable;
        if (!x.write) return error.AccessDenied;
        if (diskFault(h.world, .write_error)) return error.InputOutput;
        h.disk.setLength(x.node, length, fsNow(h));
        recordDisk(h, .truncate, x.node);
        h.world.diskWait(.meta);
    }

    pub fn fileLock(userdata: ?*anyopaque, file: Io.File, lock: Io.File.Lock) Io.File.LockError!void {
        const h = hostOf(userdata);
        try fsEnter(h);
        lockFd(h, file.handle, lock, false) catch |err| switch (err) {
            error.WouldBlock => unreachable,
            error.Canceled => return error.Canceled,
        };
    }

    pub fn fileTryLock(userdata: ?*anyopaque, file: Io.File, lock: Io.File.Lock) Io.File.LockError!bool {
        const h = hostOf(userdata);
        try fsEnter(h);
        lockFd(h, file.handle, lock, true) catch |err| switch (err) {
            error.WouldBlock => return false,
            error.Canceled => return error.Canceled,
        };
        return true;
    }

    pub fn fileUnlock(userdata: ?*anyopaque, file: Io.File) void {
        releaseLock(hostOf(userdata), file.handle);
    }

    pub fn fileDowngradeLock(userdata: ?*anyopaque, file: Io.File) Io.File.DowngradeLockError!void {
        const h = hostOf(userdata);
        try fsEnter(h);
        const x = handleOf(h, file.handle);
        if (x.lock != .exclusive) return;
        // Atomic, unlike unlock + lock: no other exclusive holder can get in between.
        x.node.lock_exclusive = false;
        x.node.lock_shared += 1;
        x.lock = .shared;
        x.node.lock_word +%= 1;
        futexWake(h, &x.node.lock_word, std.math.maxInt(u32));
    }

    pub fn fileHardLink(userdata: ?*anyopaque, file: Io.File, new_dir: Io.Dir, new_sub_path: []const u8, options: Io.File.HardLinkOptions) Io.File.HardLinkError!void {
        _ = options;
        const h = hostOf(userdata);
        try fsEnter(h);
        if (is_stdio.file(file)) return error.OperationUnsupported;
        return linkNode(h, handleOf(h, file.handle).node, new_dir, new_sub_path);
    }

    pub fn dirHardLink(userdata: ?*anyopaque, old_dir: Io.Dir, old_sub_path: []const u8, new_dir: Io.Dir, new_sub_path: []const u8, options: Io.Dir.HardLinkOptions) Io.Dir.HardLinkError!void {
        _ = options;
        const h = hostOf(userdata);
        try fsEnter(h);
        const node = try h.disk.lookup(dirNode(h, old_dir), old_sub_path);
        return linkNode(h, node, new_dir, new_sub_path);
    }

    fn linkNode(h: *Host, node: *Disk.Node, new_dir: Io.Dir, new_sub_path: []const u8) Io.File.HardLinkError!void {
        if (node.kind == .dir) return error.PermissionDenied;
        const p = try h.disk.resolveParent(dirNode(h, new_dir), new_sub_path);
        if (p.isDot() or Disk.find(p.dir, p.name) != null) return error.PathAlreadyExists;
        if (diskFault(h.world, .no_space)) return error.NoSpaceLeft;
        h.disk.link(p.dir, p.name, node, fsNow(h));
        recordDisk(h, .link, node);
        h.world.diskWait(.meta);
    }

    pub fn dirCreateDir(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, permissions: Io.Dir.Permissions) Io.Dir.CreateDirError!void {
        const h = hostOf(userdata);
        try fsEnter(h);
        const p = try h.disk.resolveParent(dirNode(h, dir), sub_path);
        if (p.isDot() or Disk.find(p.dir, p.name) != null) return error.PathAlreadyExists;
        if (diskFault(h.world, .no_space)) return error.NoSpaceLeft;
        const n = h.disk.newNode(.dir, permissions, fsNow(h));
        h.disk.link(p.dir, p.name, n, fsNow(h));
        recordDisk(h, .mkdir, n);
        h.world.diskWait(.meta);
    }

    pub fn dirCreateDirPath(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, permissions: Io.Dir.Permissions) Io.Dir.CreateDirPathError!Io.Dir.CreatePathStatus {
        const h = hostOf(userdata);
        try fsEnter(h);
        // Validates the whole path (length, NUL bytes) before creating anything.
        _ = h.disk.resolveParent(dirNode(h, dir), sub_path) catch |err| switch (err) {
            error.FileNotFound => {}, // a missing parent is what this op creates
            else => |e| return e,
        };
        var cur = if (sub_path[0] == '/') h.disk.root else dirNode(h, dir);
        if (cur.kind != .dir) return error.NotDir;
        var status: Io.Dir.CreatePathStatus = .existed;
        var it = std.mem.tokenizeScalar(u8, sub_path, '/');
        while (it.next()) |c| {
            if (std.mem.eql(u8, c, ".")) continue;
            if (std.mem.eql(u8, c, "..")) {
                cur = cur.parent orelse h.disk.root;
                status = .existed;
                continue;
            }
            if (Disk.find(cur, c)) |n| {
                if (n.kind != .dir) return error.NotDir;
                cur = n;
                status = .existed;
                continue;
            }
            if (diskFault(h.world, .no_space)) return error.NoSpaceLeft;
            const n = h.disk.newNode(.dir, permissions, fsNow(h));
            h.disk.link(cur, c, n, fsNow(h));
            recordDisk(h, .mkdir, n);
            h.world.diskWait(.meta);
            cur = n;
            status = .created;
        }
        return status;
    }

    pub fn dirCreateDirPathOpen(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, permissions: Io.Dir.Permissions, options: Io.Dir.OpenOptions) Io.Dir.CreateDirPathOpenError!Io.Dir {
        _ = try dirCreateDirPath(userdata, dir, sub_path, permissions);
        return dirOpenDir(userdata, dir, sub_path, options);
    }

    pub fn dirOpenDir(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
        _ = options;
        const h = hostOf(userdata);
        try fsEnter(h);
        const n = try h.disk.lookup(dirNode(h, dir), sub_path);
        if (n.kind != .dir) return error.NotDir;
        const fd = openFile(h, .{ .node = n, .read = true, .write = false });
        recordDisk(h, .open, n);
        h.world.diskWait(.none);
        return .{ .handle = fd };
    }

    pub fn dirStat(userdata: ?*anyopaque, dir: Io.Dir) Io.Dir.StatError!Io.Dir.Stat {
        const h = hostOf(userdata);
        try fsEnter(h);
        return statOf(dirNode(h, dir));
    }

    pub fn dirStatFile(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
        _ = options;
        const h = hostOf(userdata);
        try fsEnter(h);
        return statOf(try h.disk.lookup(dirNode(h, dir), sub_path));
    }

    pub fn dirAccess(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.AccessOptions) Io.Dir.AccessError!void {
        _ = options;
        const h = hostOf(userdata);
        try fsEnter(h);
        _ = h.disk.lookup(dirNode(h, dir), sub_path) catch |err| switch (err) {
            error.NotDir => return error.FileNotFound, // as Threaded maps ENOTDIR
            else => |e| return e,
        };
    }

    pub fn dirCreateFile(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
        const h = hostOf(userdata);
        try fsEnter(h);
        const p = try h.disk.resolveParent(dirNode(h, dir), sub_path);
        if (p.isDot() or p.trailing_slash) return error.IsDir;
        var created = false;
        const n = if (Disk.find(p.dir, p.name)) |n| blk: {
            if (options.exclusive) return error.PathAlreadyExists;
            if (n.kind == .dir) return error.IsDir;
            break :blk n;
        } else blk: {
            if (diskFault(h.world, .no_space)) return error.NoSpaceLeft;
            const n = h.disk.newNode(.file, options.permissions, fsNow(h));
            h.disk.link(p.dir, p.name, n, fsNow(h));
            created = true;
            break :blk n;
        };
        if (!created and options.truncate and n.data.items.len > 0) h.disk.setLength(n, 0, fsNow(h));
        const fd = openFile(h, .{ .node = n, .read = options.read, .write = true });
        errdefer closeFd(h, fd);
        if (options.lock != .none) try lockFd(h, fd, options.lock, options.lock_nonblocking);
        recordDisk(h, .create, n);
        h.world.diskWait(if (created) .meta else .none);
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }

    pub fn dirOpenFile(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
        const h = hostOf(userdata);
        try fsEnter(h);
        const n = try h.disk.lookup(dirNode(h, dir), sub_path);
        if (n.kind == .dir and (!options.allow_directory or options.isWrite())) return error.IsDir;
        const fd = openFile(h, .{
            .node = n,
            .read = options.isRead() and !options.path_only,
            .write = options.isWrite() and !options.path_only,
        });
        errdefer closeFd(h, fd);
        if (options.lock != .none) try lockFd(h, fd, options.lock, options.lock_nonblocking);
        recordDisk(h, .open, n);
        h.world.diskWait(.none);
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }

    pub fn dirCreateFileAtomic(userdata: ?*anyopaque, dir: Io.Dir, dest_path: []const u8, options: Io.Dir.CreateFileAtomicOptions) Io.Dir.CreateFileAtomicError!Io.File.Atomic {
        // Same steps as `Io.Threaded` without O_TMPFILE: a randomly named file next to the
        // destination, renamed (or linked) into place later.
        const h = hostOf(userdata);
        const hio = h.io();
        if (Io.Dir.path.dirname(dest_path)) |dirname| {
            const new_dir = if (options.make_path)
                dir.createDirPathOpen(hio, dirname, .{}) catch |err| switch (err) {
                    error.IsDir,
                    error.Streaming,
                    error.DiskQuota,
                    error.PathAlreadyExists,
                    error.LinkQuotaExceeded,
                    error.PipeBusy,
                    error.FileTooBig,
                    error.FileLocksUnsupported,
                    error.DeviceBusy,
                    => return error.Unexpected,
                    else => |e| return e,
                }
            else
                try dir.openDir(hio, dirname, .{});
            return atomicFileInit(hio, Io.Dir.path.basename(dest_path), options.permissions, new_dir, true);
        }
        return atomicFileInit(hio, dest_path, options.permissions, dir, false);
    }

    fn atomicFileInit(hio: Io, dest_basename: []const u8, permissions: Io.File.Permissions, dir: Io.Dir, close_dir_on_deinit: bool) Io.Dir.CreateFileAtomicError!Io.File.Atomic {
        while (true) {
            var random_integer: u64 = undefined;
            hio.random(std.mem.asBytes(&random_integer));
            const tmp_sub_path = std.fmt.hex(random_integer);
            const file = dir.createFile(hio, &tmp_sub_path, .{ .permissions = permissions, .exclusive = true }) catch |err| switch (err) {
                error.PathAlreadyExists, error.DeviceBusy, error.FileBusy => continue,
                error.IsDir, error.FileTooBig, error.FileLocksUnsupported, error.PipeBusy => return error.Unexpected,
                else => |e| return e,
            };
            return .{
                .file = file,
                .file_basename_hex = random_integer,
                .dest_sub_path = dest_basename,
                .file_open = true,
                .file_exists = true,
                .close_dir_on_deinit = close_dir_on_deinit,
                .dir = dir,
            };
        }
    }

    pub fn dirClose(userdata: ?*anyopaque, dirs: []const Io.Dir) void {
        const h = hostOf(userdata);
        for (dirs) |d| {
            if (d.handle == std.posix.AT.FDCWD) std.debug.panic("norn: closing Dir.cwd() is illegal (host {s})", .{h.name});
            recordDisk(h, .close, handleOf(h, d.handle).node);
            closeFd(h, d.handle);
        }
    }

    pub fn dirRead(userdata: ?*anyopaque, r: *Io.Dir.Reader, buffer: []Io.Dir.Entry) Io.Dir.Reader.Error!usize {
        const h = hostOf(userdata);
        try fsEnter(h);
        switch (r.state) {
            .reset => {
                r.index = 0;
                r.state = .reading;
            },
            .reading => {},
            .finished => return 0,
        }
        const entries = dirNode(h, r.dir).entries.items;
        // Names are copied into the reader's buffer: they must stay valid until the next
        // call even if the directory changes. `r.index` is the position in the sorted
        // entries, so entries added or removed meanwhile may be skipped or seen twice,
        // which POSIX allows.
        var used: usize = 0;
        var n: usize = 0;
        while (n < buffer.len and r.index < entries.len) {
            const e = entries[r.index];
            if (used + e.name.len > r.buffer.len) break;
            const name = r.buffer[used..][0..e.name.len];
            @memcpy(name, e.name);
            buffer[n] = .{ .name = name, .kind = kindOf(e.node), .inode = e.node.ino };
            used += e.name.len;
            n += 1;
            r.index += 1;
        }
        if (r.index >= entries.len) r.state = .finished;
        h.world.diskWait(.none);
        return n;
    }

    pub fn dirDeleteFile(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8) Io.Dir.DeleteFileError!void {
        const h = hostOf(userdata);
        try fsEnter(h);
        const p = try h.disk.resolveParent(dirNode(h, dir), sub_path);
        if (p.isDot()) return error.IsDir;
        const n = Disk.find(p.dir, p.name) orelse return error.FileNotFound;
        if (n.kind == .dir) return error.IsDir;
        if (p.trailing_slash) return error.NotDir;
        h.disk.unlink(p.dir, p.name, fsNow(h));
        recordDisk(h, .unlink, n);
        h.world.diskWait(.meta);
    }

    pub fn dirDeleteDir(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8) Io.Dir.DeleteDirError!void {
        const h = hostOf(userdata);
        try fsEnter(h);
        const p = try h.disk.resolveParent(dirNode(h, dir), sub_path);
        if (std.mem.eql(u8, p.name, ".")) return error.BadPathName; // EINVAL
        if (std.mem.eql(u8, p.name, "..")) return error.DirNotEmpty; // ENOTEMPTY
        const n = Disk.find(p.dir, p.name) orelse return error.FileNotFound;
        if (n.kind != .dir) return error.NotDir;
        if (n.entries.items.len > 0) return error.DirNotEmpty;
        h.disk.unlink(p.dir, p.name, fsNow(h));
        recordDisk(h, .rmdir, n);
        h.world.diskWait(.meta);
    }

    pub fn dirRename(userdata: ?*anyopaque, old_dir: Io.Dir, old_sub_path: []const u8, new_dir: Io.Dir, new_sub_path: []const u8) Io.Dir.RenameError!void {
        return renameImpl(hostOf(userdata), old_dir, old_sub_path, new_dir, new_sub_path, false) catch |err| switch (err) {
            error.PathAlreadyExists, error.OperationUnsupported => unreachable,
            else => |e| return e,
        };
    }

    pub fn dirRenamePreserve(userdata: ?*anyopaque, old_dir: Io.Dir, old_sub_path: []const u8, new_dir: Io.Dir, new_sub_path: []const u8) Io.Dir.RenamePreserveError!void {
        return renameImpl(hostOf(userdata), old_dir, old_sub_path, new_dir, new_sub_path, true);
    }

    fn renameImpl(h: *Host, old_dir: Io.Dir, old_sub_path: []const u8, new_dir: Io.Dir, new_sub_path: []const u8, preserve: bool) Io.Dir.RenamePreserveError!void {
        try fsEnter(h);
        const op = try h.disk.resolveParent(dirNode(h, old_dir), old_sub_path);
        const np = try h.disk.resolveParent(dirNode(h, new_dir), new_sub_path);
        if (op.isDot() or np.isDot()) return error.BadPathName;
        const src = Disk.find(op.dir, op.name) orelse return error.FileNotFound;
        if ((op.trailing_slash or np.trailing_slash) and src.kind != .dir) return error.NotDir;
        const dst = Disk.find(np.dir, np.name);
        if (preserve and dst != null) return error.PathAlreadyExists;
        if (dst == src) return;
        if (dst) |d| switch (src.kind) {
            .dir => {
                if (d.kind != .dir) return error.NotDir;
                if (d.entries.items.len > 0) return error.DirNotEmpty;
            },
            .file => if (d.kind == .dir) return error.IsDir,
        };
        if (src.kind == .dir and Disk.isWithin(np.dir, src)) return error.BadPathName; // EINVAL
        if (diskFault(h.world, .no_space)) return error.NoSpaceLeft;
        h.disk.rename(op.dir, op.name, np.dir, np.name, fsNow(h));
        recordDisk(h, .rename, src);
        h.world.diskWait(.meta);
    }

    pub fn processCurrentPath(userdata: ?*anyopaque, buffer: []u8) std.process.CurrentPathError!usize {
        const h = hostOf(userdata);
        if (h.cwd != h.disk.root and h.cwd.nlink == 0) return error.CurrentDirUnlinked;
        var buf: [Disk.max_path_bytes]u8 = undefined;
        const path = h.disk.dirPath(h.cwd, &buf) catch return error.NameTooLong;
        if (path.len > buffer.len) return error.NameTooLong;
        @memcpy(buffer[0..path.len], path);
        return path.len;
    }

    pub fn processSetCurrentDir(userdata: ?*anyopaque, dir: Io.Dir) std.process.SetCurrentDirError!void {
        const h = hostOf(userdata);
        const n = dirNode(h, dir);
        if (n.kind != .dir) return error.NotDir;
        h.cwd = n;
    }

    pub fn processSetCurrentPath(userdata: ?*anyopaque, path: []const u8) std.process.SetCurrentPathError!void {
        const h = hostOf(userdata);
        try fsEnter(h);
        const n = try h.disk.lookup(h.cwd, path);
        if (n.kind != .dir) return error.NotDir;
        h.cwd = n;
    }

    pub fn netListenIp(userdata: ?*anyopaque, address: *const Io.net.IpAddress, options: Io.net.IpAddress.ListenOptions) Io.net.IpAddress.ListenError!Io.net.Socket {
        const h = hostOf(userdata);
        const w = h.world;
        if (w.current) |t| if (takeCancel(t)) return error.Canceled;
        if (options.mode != .stream) return error.SocketModeUnsupported;
        if (options.protocol != .tcp) return error.ProtocolUnsupportedBySystem;
        const ip4 = switch (address.*) {
            .ip4 => |a| a,
            .ip6 => return error.AddressFamilyUnsupported,
        };
        const l = try w.net.listen(h.index, ip4, options.kernel_backlog);
        const fd = openFd(h, .{ .listener = l });
        recordNet(h, .listen, l.address.port, 0);
        return .{ .handle = fd, .address = .{ .ip4 = l.address } };
    }

    pub fn netBindIp(userdata: ?*anyopaque, address: *const Io.net.IpAddress, options: Io.net.IpAddress.BindOptions) Io.net.IpAddress.BindError!Io.net.Socket {
        const h = hostOf(userdata);
        const w = h.world;
        if (w.current) |t| if (takeCancel(t)) return error.Canceled;
        if (options.mode != .dgram) return error.SocketModeUnsupported;
        if (options.protocol) |p| if (p != .udp) return error.ProtocolUnsupportedBySystem;
        if (options.allow_broadcast) return error.OptionUnsupported;
        const ip4 = switch (address.*) {
            .ip4 => |a| a,
            .ip6 => return error.AddressFamilyUnsupported,
        };
        const d = try w.net.bind(h.index, ip4);
        const fd = openFd(h, .{ .dgram = d });
        recordNet(h, .bind, d.id, d.address.port);
        return .{ .handle = fd, .address = .{ .ip4 = d.address } };
    }

    pub fn netAccept(userdata: ?*anyopaque, server: Io.net.Socket.Handle, options: Io.net.Server.AcceptOptions) Io.net.Server.AcceptError!Io.net.Socket {
        _ = options;
        const h = hostOf(userdata);
        const w = h.world;
        if (w.current) |t| if (takeCancel(t)) return error.Canceled;
        while (true) {
            const word = h.net_word;
            const l = switch (fdOf(h, server).*) {
                .listener => |l| l,
                else => return error.SocketNotListening,
            };
            if (w.net.accept(l)) |e| {
                const fd = openFd(h, .{ .stream = e });
                recordNet(h, .accept, e.conn.id, 0);
                w.maybeYield();
                return .{ .handle = fd, .address = .{ .ip4 = e.remote } };
            }
            w.waitNet(h, word, null) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => unreachable,
            };
        }
    }

    pub fn netConnectIp(userdata: ?*anyopaque, address: *const Io.net.IpAddress, options: Io.net.IpAddress.ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket {
        const h = hostOf(userdata);
        const w = h.world;
        if (w.current) |t| if (takeCancel(t)) return error.Canceled;
        if (options.mode != .stream) return error.SocketModeUnsupported;
        const ip4 = switch (address.*) {
            .ip4 => |a| a,
            .ip6 => return error.AddressFamilyUnsupported,
        };
        const target = w.net.hostOfIp(ip4.bytes, h.index) orelse return error.HostUnreachable;
        // With no timeout given, give up as a retransmitting sender would.
        const deadline = deadlineOf(h, options.timeout) orelse w.vt + Net.give_up_ns;
        var rto: u64 = std.time.ns_per_s;
        while (true) {
            if (w.net.routable(h.index, target)) {
                try w.netSleep(w.net.latency(h.index, target)); // SYN on the wire
                if (w.net.routable(h.index, target)) switch (w.net.syn(h.index, target, ip4.port)) {
                    .refused => {
                        try w.netSleep(w.net.latency(target, h.index));
                        recordNet(h, .refused, 0, ip4.port);
                        return error.ConnectionRefused;
                    },
                    .dropped => {},
                    .accepted => |e| {
                        w.netNotify(); // the listener has a new connection
                        w.netSleep(w.net.latency(target, h.index)) catch |err| {
                            w.net.close(e, w.vt);
                            return err;
                        };
                        const fd = openFd(h, .{ .stream = e });
                        recordNet(h, .connect, e.conn.id, 0);
                        return .{ .handle = fd, .address = address.* };
                    },
                };
            }
            // The SYN was lost (partition, host down, backlog full): retry with backoff.
            if (w.vt + rto >= deadline) {
                if (deadline > w.vt) try w.netSleep(deadline - w.vt);
                return error.Timeout;
            }
            try w.netSleep(rto);
            rto *= 2;
        }
    }

    pub fn netSocketCreatePair(userdata: ?*anyopaque, options: Io.net.Socket.CreatePairOptions) Io.net.Socket.CreatePairError![2]Io.net.Socket {
        const h = hostOf(userdata);
        if (h.world.current) |t| if (takeCancel(t)) return error.Canceled;
        if (options.mode != .stream) return error.SocketModeUnsupported;
        if (options.family != .ip4) return error.AddressFamilyUnsupported;
        const ends = h.world.net.pair(h.index);
        var out: [2]Io.net.Socket = undefined;
        for (ends, &out) |e, *o| o.* = .{ .handle = openFd(h, .{ .stream = e }), .address = .{ .ip4 = e.local } };
        recordNet(h, .connect, ends[0].conn.id, 0);
        return out;
    }

    pub fn netWriteFile(userdata: ?*anyopaque, handle: Io.net.Socket.Handle, header: []const u8, reader: *Io.File.Reader, limit: Io.Limit) Io.net.Stream.Writer.WriteFileError!usize {
        _ = .{ userdata, handle, header, reader, limit };
        return error.Unimplemented; // std falls back to read + write
    }

    pub fn netClose(userdata: ?*anyopaque, sockets: []const Io.net.Socket) void {
        const h = hostOf(userdata);
        const w = h.world;
        for (sockets) |sock| {
            switch (fdOf(h, sock.handle).*) {
                .listener => |l| w.net.closeListener(l, w.vt),
                .stream => |e| {
                    recordNet(h, .close, e.conn.id, 0);
                    w.net.close(e, w.vt);
                },
                .dgram => |d| {
                    recordNet(h, .close_dgram, d.id, 0);
                    w.net.closeDgram(d);
                },
                .file => std.debug.panic("norn: netClose on file handle {d} (host {s})", .{ sock.handle, h.name }),
            }
            closeFd(h, sock.handle);
        }
        w.netNotify();
    }

    pub fn netShutdown(userdata: ?*anyopaque, handle: Io.net.Socket.Handle, how: Io.net.ShutdownHow) Io.net.ShutdownError!void {
        const h = hostOf(userdata);
        const w = h.world;
        if (w.current) |t| if (takeCancel(t)) return error.Canceled;
        const e = streamOf(h, handle) orelse return error.SocketUnconnected;
        try w.net.shutdown(e, w.vt, how);
        recordNet(h, .shutdown, e.conn.id, @backingInt(how));
        w.netNotify();
    }

    /// Names are the World's host names (case-insensitive), "localhost", or IPv4 literals.
    /// There is no DNS server to fail; lookups are instant.
    pub fn netLookup(userdata: ?*anyopaque, host_name: Io.net.HostName, resolved: *Io.Queue(Io.net.HostName.LookupResult), options: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
        const h = hostOf(userdata);
        const w = h.world;
        const hio = h.io();
        defer resolved.close(hio);
        if (w.current) |t| if (takeCancel(t)) return error.Canceled;
        if (options.family == .ip6) return error.UnknownHostName;
        const name = host_name.bytes;
        const bytes: [4]u8 = blk: {
            if (Io.net.IpAddress.parseIp4(name, options.port)) |a| break :blk a.ip4.bytes else |_| {}
            if (std.ascii.eqlIgnoreCase(name, "localhost")) break :blk .{ 127, 0, 0, 1 };
            for (w.hosts) |*o| if (std.ascii.eqlIgnoreCase(name, o.name)) break :blk Net.hostIp(o.index);
            return error.UnknownHostName;
        };
        recordNet(h, .lookup, 0, 0);
        const address: Io.net.HostName.LookupResult = .{ .address = .{ .ip4 = .{ .bytes = bytes, .port = options.port } } };
        const put = if (options.canonical_name_buffer) |buf| blk: {
            @memcpy(buf[0..name.len], name);
            break :blk resolved.putAll(hio, &.{ address, .{ .canonical_name = .{ .bytes = buf[0..name.len] } } });
        } else resolved.putOne(hio, address);
        put catch |err| switch (err) {
            error.Closed => unreachable, // must not be closed until this returns
            error.Canceled => return error.Canceled,
        };
    }
};

fn appendAll(gpa: Allocator, list: *std.ArrayList(u8), bytes: []const u8) void {
    list.appendSlice(gpa, bytes) catch @panic("norn: out of memory");
}

/// The vtable: implemented ops come from `impl`; every other op panics through
/// `norn.unsupported` with its name. Nothing passes through to the OS.
const vtable: Io.VTable = blk: {
    var v: Io.VTable = undefined;
    const info = @typeInfo(Io.VTable).@"struct";
    for (info.field_names, info.field_types) |name, T| {
        @field(v, name) = if (@hasDecl(impl, name))
            &@field(impl, name)
        else
            Unsupported(name, @typeInfo(T).pointer.child).f;
    }
    break :blk v;
};

fn Unsupported(comptime name: []const u8, comptime F: type) type {
    const info = @typeInfo(F).@"fn";
    const P = struct {
        fn t(comptime i: usize) type {
            return info.param_types[i].?;
        }
    };
    const R = info.return_type.?;
    return switch (info.param_types.len) {
        1 => struct {
            fn f(_: P.t(0)) R {
                root.unsupported(name);
            }
        },
        2 => struct {
            fn f(_: P.t(0), _: P.t(1)) R {
                root.unsupported(name);
            }
        },
        3 => struct {
            fn f(_: P.t(0), _: P.t(1), _: P.t(2)) R {
                root.unsupported(name);
            }
        },
        4 => struct {
            fn f(_: P.t(0), _: P.t(1), _: P.t(2), _: P.t(3)) R {
                root.unsupported(name);
            }
        },
        5 => struct {
            fn f(_: P.t(0), _: P.t(1), _: P.t(2), _: P.t(3), _: P.t(4)) R {
                root.unsupported(name);
            }
        },
        6 => struct {
            fn f(_: P.t(0), _: P.t(1), _: P.t(2), _: P.t(3), _: P.t(4), _: P.t(5)) R {
                root.unsupported(name);
            }
        },
        7 => struct {
            fn f(_: P.t(0), _: P.t(1), _: P.t(2), _: P.t(3), _: P.t(4), _: P.t(5), _: P.t(6)) R {
                root.unsupported(name);
            }
        },
        else => @compileError("norn: no unsupported-op stub for " ++ name),
    };
}
