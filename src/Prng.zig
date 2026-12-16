//! xoshiro256** seeded through splitmix64. norn has its own copy so that a seed keeps
//! producing the same run when std's PRNGs change between Zig releases.

const Prng = @This();

s: [4]u64,

pub fn init(seed: u64) Prng {
    var sm = seed;
    var p: Prng = undefined;
    for (&p.s) |*x| x.* = splitmix64(&sm);
    return p;
}

pub fn splitmix64(state: *u64) u64 {
    state.* +%= 0x9e3779b97f4a7c15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

pub fn next(p: *Prng) u64 {
    const s = &p.s;
    const result = rotl(s[1] *% 5, 7) *% 9;
    const t = s[1] << 17;
    s[2] ^= s[0];
    s[3] ^= s[1];
    s[1] ^= s[2];
    s[0] ^= s[3];
    s[2] ^= t;
    s[3] = rotl(s[3], 45);
    return result;
}

/// Uniform in `[0, n)`. `n` must be non-zero. Uses Lemire's method with rejection, so
/// there is no modulo bias.
pub fn below(p: *Prng, n: u64) u64 {
    @import("std").debug.assert(n != 0);
    while (true) {
        const m: u128 = @as(u128, p.next()) * n;
        const low: u64 = @truncate(m);
        if (low >= n or low >= (0 -% n) % n) return @intCast(m >> 64);
    }
}

/// True with probability `num / den`.
pub fn chance(p: *Prng, num: u64, den: u64) bool {
    return p.below(den) < num;
}

pub fn fill(p: *Prng, buf: []u8) void {
    var i: usize = 0;
    while (i < buf.len) {
        const x = p.next();
        const n = @min(8, buf.len - i);
        for (0..n) |k| buf[i + k] = @truncate(x >> @intCast(8 * k));
        i += n;
    }
}

fn rotl(x: u64, comptime k: u6) u64 {
    return std.math.rotl(u64, x, k);
}

const std = @import("std");

test "same seed, same stream; different seed, different stream" {
    var a: Prng = .init(42);
    var b: Prng = .init(42);
    var c: Prng = .init(43);
    var differs = false;
    for (0..100) |_| {
        const x = a.next();
        try std.testing.expectEqual(x, b.next());
        if (x != c.next()) differs = true;
    }
    try std.testing.expect(differs);
}

test "below stays in range and hits every value" {
    var p: Prng = .init(1);
    var seen: [7]bool = @splat(false);
    for (0..1000) |_| {
        const v = p.below(7);
        try std.testing.expect(v < 7);
        seen[@intCast(v)] = true;
    }
    for (seen) |s| try std.testing.expect(s);
}

test "known xoshiro256** output for a fixed state" {
    // Reference values from the xoshiro256** paper's C code, state {1, 2, 3, 4}.
    var p: Prng = .{ .s = .{ 1, 2, 3, 4 } };
    try std.testing.expectEqual(@as(u64, 11520), p.next());
    try std.testing.expectEqual(@as(u64, 0), p.next());
    try std.testing.expectEqual(@as(u64, 1509978240), p.next());
    try std.testing.expectEqual(@as(u64, 1215971899390074240), p.next());
}
