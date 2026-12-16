//! norn: a deterministic simulation implementation of `std.Io`.
//! Status: M0 (survey). Nothing is implemented yet.

const std = @import("std");

/// Called by every `std.Io` operation norn does not model. Never falls back to real I/O.
pub fn unsupported(comptime op: []const u8) noreturn {
    @panic("norn: unsupported std.Io operation: " ++ op);
}

test {
    std.testing.refAllDecls(@This());
}
