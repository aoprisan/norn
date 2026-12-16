//! A simulated world: hosts, tasks, the seeded scheduler, the virtual clock and the trace.
//!
//! Everything runs on the calling OS thread. Tasks are fibers; the scenario (the code that
//! calls `runFor` / `runUntil`) runs on the original stack and drives the scheduler.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const assert = std.debug.assert;

const fiber = @import("fiber.zig");
const Prng = @import("Prng.zig");
const Trace = @import("Trace.zig");
const root = @import("root.zig");

const World = @This();

pub const Duration = Io.Duration;
pub const Timestamp = Io.Timestamp;

pub const Faults = enum {
    none,
    /// Each seed draws its own fault mix. No faults are modelled yet (M1), so this is
    /// currently the same as `none`.
    swarm,
};

pub const Config = struct {
    /// 0 picks `default_seed`. The seed is always printed with a failure.
    seed: u64 = 0,
    hosts: []const []const u8,
    faults: Faults = .none,
    max_steps: u64 = 50_000_000,
    max_virtual_time: Duration = .fromSeconds(3600),
    stack_size: usize = 256 * 1024,
    trace: Trace.Mode = .ring,
};

pub const default_seed: u64 = 0x9e3779b97f4a7c15;

pub const InitError = error{ OutOfMemory, TooManyHosts, DuplicateHost };
pub const SpawnError = error{ OutOfMemory, UnknownHost };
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

    const Kind = enum { future, group, root };
    const Start = union(enum) {
        with_result: *const fn (context: *const anyopaque, result: *anyopaque) void,
        no_result: *const fn (context: *const anyopaque) void,
    };
    const State = enum { runnable, running, blocked, done };
    const Wait = enum { none, futex, await, group, sleep };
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
        };
        h.stderr_writer = .initStreaming(.stderr(), h.io(), &.{});
    }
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
    }
    gpa.free(w.hosts);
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
    for (w.live.items) |t| {
        if (t.state == .done) continue;
        try out.print("  task {d} ({t}) on {s}: {t}", .{ t.id, t.kind, t.host.name, t.state });
        if (t.state == .blocked) try out.print(", waiting: {t}", .{t.wait});
        try out.writeByte('\n');
    }
    var buf: [Trace.ring_len]Trace.Event = undefined;
    const events = w.trace.tail(&buf);
    if (events.len > 0) {
        try out.print("last {d} events:\n", .{events.len});
        for (events) |e| try out.print("  {d:>8} t={f} host={d} task={d} {t} {d}\n", .{
            e.step, ns(e.time), e.host, e.task, e.kind, e.arg,
        });
    }
}

// ---------------------------------------------------------------------------------------
// Scheduler
// ---------------------------------------------------------------------------------------

const DriveResult = enum { cond_true, quiescent, reached_limit };

fn drive(w: *World, limit: u64, cond: ?*const fn (*World) bool) RunError!DriveResult {
    assert(w.current == null); // runFor/runUntil must not be called from a task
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
        const next = w.nextTimer() orelse return .quiescent;
        if (next > limit) return .reached_limit;
        try w.advanceTo(next);
        w.fireTimers();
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
    if (t.wait == .futex) {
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
    w.freeTask(t);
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

fn clockNow(w: *const World, clock: Io.Clock) i96 {
    return w.clockBase(clock) + w.vt;
}

/// Absolute virtual-time deadline for a timeout, or null for `.none`.
fn deadlineOf(w: *const World, timeout: Io.Timeout) ?u64 {
    return switch (timeout) {
        .none => null,
        .duration => |d| w.vt +| durationNs(d.raw),
        .deadline => |d| blk: {
            const rel = d.raw.nanoseconds - w.clockBase(d.clock);
            break :blk if (rel <= w.vt) w.vt else std.math.lossyCast(u64, rel);
        },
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
        const w = hostOf(userdata).world;
        const t = w.requireTask("futexWait");
        if (takeCancel(t)) return error.Canceled;
        if (@atomicLoad(u32, ptr, .acquire) != expected) return;
        const deadline = w.deadlineOf(timeout);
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
        switch (operation) {
            .file_write_streaming => |op| {
                const out = switch (op.file.handle) {
                    1 => &h.stdout,
                    2 => &h.stderr,
                    else => root.unsupported("operate(.file_write_streaming) on a file"),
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
                if (op.file.handle != 0) root.unsupported("operate(.file_read_streaming) on a file");
                return .{ .file_read_streaming = error.EndOfStream };
            },
            .device_io_control => root.unsupported("operate(.device_io_control)"),
            .net_receive => root.unsupported("operate(.net_receive)"),
            .net_send => root.unsupported("operate(.net_send)"),
            .net_read => root.unsupported("operate(.net_read)"),
            .net_write => root.unsupported("operate(.net_write)"),
        }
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
        return .fromNanoseconds(hostOf(userdata).world.clockNow(clock));
    }

    pub fn clockResolution(userdata: ?*anyopaque, clock: Io.Clock) Io.Clock.ResolutionError!Io.Duration {
        _ = userdata;
        _ = clock;
        return .fromNanoseconds(1);
    }

    pub fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
        const w = hostOf(userdata).world;
        const t = w.requireTask("sleep");
        if (takeCancel(t)) return error.Canceled;
        const deadline = w.deadlineOf(timeout);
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
        _ = userdata;
        if (!is_stdio.file(file)) root.unsupported("fileIsTty on a file");
        return false;
    }

    pub fn fileEnableAnsiEscapeCodes(userdata: ?*anyopaque, file: Io.File) Io.File.EnableAnsiEscapeCodesError!void {
        _ = userdata;
        if (!is_stdio.file(file)) root.unsupported("fileEnableAnsiEscapeCodes on a file");
        return error.NotTerminalDevice;
    }

    pub fn fileSupportsAnsiEscapeCodes(userdata: ?*anyopaque, file: Io.File) Io.Cancelable!bool {
        _ = userdata;
        if (!is_stdio.file(file)) root.unsupported("fileSupportsAnsiEscapeCodes on a file");
        return false;
    }

    // stdio is not seekable, as with a pipe; `File.Writer`/`File.Reader` then switch to
    // streaming mode. Real files arrive in M2.
    pub fn fileWritePositional(userdata: ?*anyopaque, file: Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) Io.File.WritePositionalError!usize {
        _ = .{ userdata, header, data, splat, offset };
        if (!is_stdio.file(file)) root.unsupported("fileWritePositional");
        return error.Unseekable;
    }

    pub fn fileReadPositional(userdata: ?*anyopaque, file: Io.File, data: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
        _ = .{ userdata, data, offset };
        if (!is_stdio.file(file)) root.unsupported("fileReadPositional");
        return error.Unseekable;
    }

    pub fn fileSeekBy(userdata: ?*anyopaque, file: Io.File, relative_offset: i64) Io.File.SeekError!void {
        _ = .{ userdata, relative_offset };
        if (!is_stdio.file(file)) root.unsupported("fileSeekBy");
        return error.Unseekable;
    }

    pub fn fileSeekTo(userdata: ?*anyopaque, file: Io.File, absolute_offset: u64) Io.File.SeekError!void {
        _ = .{ userdata, absolute_offset };
        if (!is_stdio.file(file)) root.unsupported("fileSeekTo");
        return error.Unseekable;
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
