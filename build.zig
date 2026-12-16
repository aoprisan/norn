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

    addRunner(b, norn, target, optimize, "sim", "src/sim/main.zig", "Run the simulation runner");
    addRunner(b, norn, target, optimize, "demo", "src/demo/main.zig", "Run the launch demo");
}

fn addRunner(
    b: *std.Build,
    norn: *std.Build.Module,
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
            .imports = &.{.{ .name = "norn", .module = norn }},
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step(name, description).dependOn(&run.step);
}
