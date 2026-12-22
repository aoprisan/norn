//! Panics inside a simulated task, on purpose. `zig build panic-check` runs it and checks
//! that, after std's panic output, norn says which seed, step, task and host it was.

const std = @import("std");
const norn = @import("norn");

fn handler(io: std.Io) !void {
    try io.sleep(.fromMilliseconds(5), .awake);
    @panic("handler bug");
}

pub fn main(init: std.process.Init) !void {
    const w = try norn.World.init(init.gpa, .{ .seed = 0x1234, .hosts = &.{ "srv", "cl" } });
    defer w.deinit();
    try w.spawn("cl", handler, .{w.io("cl")});
    try w.runFor(.fromSeconds(1));
}
