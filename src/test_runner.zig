//! A test runner for `zig build test` in projects that test with norn. Only the root file
//! can set `std_options.logFn`, and under `zig build test` the root file is the test
//! runner, so norn ships one:
//!
//!     const norn_dep = b.dependency("norn", .{ .target = target, .optimize = optimize });
//!     const tests = b.addTest(.{
//!         .root_module = ...,
//!         .test_runner = .{ .path = norn_dep.path("src/test_runner.zig"), .mode = .simple },
//!     });
//!
//! It runs every test like std's runner does (a fresh `std.testing.allocator` with a leak
//! check, `std.testing.io` and `std.testing.environ` per test). The difference is logging:
//! a `std.log` line written by simulated code goes to its host (`norn.logFn`): into the
//! trace and the failure report, and it does not fail the test. Programs under faults log
//! errors on purpose; std's runner fails any test that logs at `.err`. Lines logged
//! outside a simulation behave as with std's runner, `.err` included.
//!
//! The test module must import norn under the name "norn".

const std = @import("std");
const builtin = @import("builtin");
const norn = @import("norn");
const testing = std.testing;

pub const std_options: std.Options = .{ .logFn = log };

var log_err_count: usize = 0;

fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (norn.World.active) |w| if (w.current != null) return norn.logFn(level, scope, format, args);
    if (@backingInt(level) <= @backingInt(std.log.Level.err)) log_err_count +|= 1;
    if (@backingInt(level) <= @backingInt(testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
    }
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    for (builtin.test_functions) |t| {
        testing.environ = init.environ;
        testing.allocator_instance = .init(std.heap.page_allocator, .{
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
        });
        testing.io_instance = .init(testing.allocator, .{
            .argv0 = .init(init.args),
            .environ = init.environ,
        });
        log_err_count = 0;
        const result = t.func();
        testing.io_instance.deinit();
        const leaks = testing.allocator_instance.deinit();

        var ok = true;
        if (result) |_| {} else |err| switch (err) {
            error.SkipZigTest => {
                skipped += 1;
                continue;
            },
            else => {
                ok = false;
                std.debug.print("FAIL {s}: error.{t}\n", .{ t.name, err });
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            },
        }
        if (leaks != 0) {
            ok = false;
            std.debug.print("FAIL {s}: {d} allocation(s) leaked from std.testing.allocator\n", .{ t.name, leaks });
        }
        if (log_err_count != 0) {
            ok = false;
            std.debug.print("FAIL {s}: {d} error(s) logged outside the simulation\n", .{ t.name, log_err_count });
        }
        if (ok) passed += 1 else failed += 1;
    }
    std.debug.print("{d} passed, {d} skipped, {d} failed\n", .{ passed, skipped, failed });
    return if (failed == 0) 0 else 1;
}
