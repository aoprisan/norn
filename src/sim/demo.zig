//! `zig build demo`: the simulation runner with the kv workload (the launch demo) as the
//! default. Every flag of `zig build sim` works here too.

const std = @import("std");
const runner = @import("main.zig");

pub fn main(init: std.process.Init) !u8 {
    return runner.mainWith(init, .kv);
}
