const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const norn = b.addModule("norn", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run unit tests");
    const norn_tests = b.addTest(.{ .root_module = norn });
    test_step.dependOn(&b.addRunArtifact(norn_tests).step);

    // Tests run through norn's own test runner, the way a consumer runs theirs.
    const runner_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runner_check/log_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "norn", .module = norn }},
        }),
        .test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .simple },
    });
    test_step.dependOn(&b.addRunArtifact(runner_tests).step);

    // A panic in a simulated task must be followed by the seed (see World.PanicNote).
    const panic_exe = b.addExecutable(.{
        .name = "norn-panic-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runner_check/panic_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "norn", .module = norn }},
        }),
    });
    const panic_run = b.addRunArtifact(panic_exe);
    panic_run.addCheck(.{ .expect_term = .{ .signal = .ABRT } });
    panic_run.addCheck(.{ .expect_stderr_match = "panic: handler bug" });
    panic_run.addCheck(.{ .expect_stderr_match = "norn: the panic above happened in seed 0x0000000000001234, step " });
    panic_run.addCheck(.{ .expect_stderr_match = ", task 1 on host cl\nnorn: replay it with NORN_SEED=0x0000000000001234" });
    b.step("panic-check", "Check that a panic in a simulated task prints the seed").dependOn(&panic_run.step);

    // The program the launch demo tests. It imports only std.
    const kv = b.createModule(.{
        .root_source_file = b.path("examples/kv/kv.zig"),
        .target = target,
        .optimize = optimize,
    });

    addRunner(b, norn, kv, target, optimize, "sim", "src/sim/main.zig", "Run the simulation runner");
    addRunner(b, norn, kv, target, optimize, "demo", "src/sim/demo.zig", "Run the launch demo (kv workload)");

    // The same store, run for real: `zig build kv -- serve 0` and so on.
    const kv_exe = b.addExecutable(.{
        .name = "kv",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/kv/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "kv", .module = kv }},
        }),
    });
    b.installArtifact(kv_exe);
    const kv_run = b.addRunArtifact(kv_exe);
    kv_run.addPassthruArgs();
    b.step("kv", "Run the example key-value store for real (not simulated)").dependOn(&kv_run.step);
}

fn addRunner(
    b: *std.Build,
    norn: *std.Build.Module,
    kv: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    root: []const u8,
    description: []const u8,
) void {
    const exe = b.addExecutable(.{
        .name = b.fmt("norn-{s}", .{name}),
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "norn", .module = norn },
                .{ .name = "kv", .module = kv },
            },
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step(name, description).dependOn(&run.step);
}
