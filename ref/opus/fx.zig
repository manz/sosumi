//! The arithmetic the Opus model is written in: ref/fixed.zig's sm1 widths (24-bit words, 48-bit
//! products and sums) and libopus's fixed-point macro vocabulary (celt/fixed_generic.h,
//! silk/SigProc_FIX.h) restated on them. Every product goes through `mul`, so count.zig sees it.
//!
//! libopus keeps 16-bit quantities (opus_val16, celt_norm, SILK's Q12-Q15 coefficients) in
//! 16 bits; here they sit in a word at the same Q, with 8 bits to spare. Its 32-bit signals
//! (celt_sig, SILK's Q14 states) do not fit and are narrowed where they are stored, each stage
//! saying to what. 32-bit products and sums are accumulator values.
const std = @import("std");
const fixed = @import("ref").fixed;
const count = @import("count.zig");

pub const Word = fixed.Word;
pub const Acc = fixed.Acc;
pub const word_max = fixed.word_max;
pub const word_min = fixed.word_min;

/// A checked narrowing to a word: an overflow here is a model bug, not a saturation.
pub inline fn w(x: anytype) Word {
    return @intCast(x);
}

pub inline fn mul(a: Word, b: Word) Acc {
    count.c.mul += 1;
    return fixed.mul(a, b);
}

/// Arithmetic shift right by s (left for negative s), as VSHR32.
pub inline fn shr(x: Acc, s: i32) Acc {
    if (s >= 0) return if (s >= 47) (if (x < 0) -1 else 0) else x >> @intCast(s);
    return x << @intCast(-s);
}

/// Round to nearest, half up, then shift right: PSHR32.
pub inline fn pshr(x: Acc, s: u6) Acc {
    if (s == 0) return x;
    return (x + (@as(Acc, 1) << (s - 1))) >> s;
}

/// a * b >> s, truncating: MULT16_16_Q15 for s = 15, S_MUL / MULT16_32_Q15 alike.
pub inline fn mulShr(a: Word, b: Word, comptime s: u6) Acc {
    return mul(a, b) >> s;
}

/// round(a * b / 2^s): MULT16_16_P15 for s = 15.
pub inline fn mulRnd(a: Word, b: Word, comptime s: u6) Acc {
    return pshr(mul(a, b), s);
}

pub inline fn mulQ15(a: Word, b: Word) Word {
    return w(mulShr(a, b, 15));
}

pub inline fn mulP15(a: Word, b: Word) Word {
    return w(mulRnd(a, b, 15));
}

/// Saturate to a word.
pub inline fn sat(x: Acc) Word {
    return fixed.sat(x);
}

pub inline fn satTo(x: anytype, lim: Acc) Acc {
    return std.math.clamp(@as(Acc, x), -lim, lim);
}

pub inline fn sat16(x: anytype) i16 {
    return @intCast(std.math.clamp(@as(Acc, x), -32768, 32767));
}

/// floor(log2(x)) for x > 0 (celt_ilog2), the redundant sign bits on sm1.
pub inline fn ilog2(x: Acc) i32 {
    std.debug.assert(x > 0);
    return 47 - @as(i32, @clz(@as(u48, @bitCast(x))));
}

/// A table read, counted.
pub inline fn lut(comptime T: type, t: []const T, i: usize) T {
    count.c.lut += 1;
    return t[i];
}

/// Largest |x| over a block (celt_maxabs32).
pub fn maxAbs(x: []const Word) Acc {
    var m: Acc = 0;
    for (x) |v| m = @max(m, abs(v));
    return m;
}

pub inline fn abs(x: anytype) Acc {
    const v: Acc = x;
    return if (v < 0) -v else v;
}

const testing = std.testing;

test "pshr rounds half up and shr shifts both ways" {
    try testing.expectEqual(@as(Acc, 2), pshr(3, 1));
    try testing.expectEqual(@as(Acc, -1), pshr(-3, 1));
    try testing.expectEqual(@as(Acc, 12), shr(3, -2));
    try testing.expectEqual(@as(i32, 0), ilog2(1));
    try testing.expectEqual(@as(i32, 46), ilog2(@as(Acc, 1) << 46));
}
