//! The SILK parameter path's two-word arithmetic. libopus keeps LPC polynomials, reflection
//! coefficients and gains in 32 bits and multiplies them 32 x 32 -> 64 (silk/SigProc_FIX.h,
//! silk/macros.h). Here a 32-bit value is a two-word quantity, and each such product is four
//! 16 x 16 partial products in the 48-bit accumulator, recombined exactly: the results equal
//! libopus's bit for bit. Only the per-frame parameter decode uses these; the per-sample
//! signal path stays in single words.
const std = @import("std");
const fx = @import("../fx.zig");

const Acc = fx.Acc;

/// floor(a * b / 2^k) for k >= 16, exact (|result| < 2^47).
pub fn mulFloor(a: i32, b: i32, comptime k: u6) Acc {
    comptime std.debug.assert(k >= 16);
    const ah: i32 = a >> 16;
    const al: i32 = a & 0xffff;
    const bh: i32 = b >> 16;
    const bl: i32 = b & 0xffff;
    const p2 = fx.mul(fx.w(ah), fx.w(bh));
    const p1 = fx.mul(fx.w(ah), fx.w(bl)) + fx.mul(fx.w(al), fx.w(bh));
    const p0 = fx.mul(fx.w(al), fx.w(bl));
    // a b / 2^16 = p2 2^16 + p1 + p0 / 2^16, and p0 >= 0
    const y: Acc = (p2 << 16) + p1 + (p0 >> 16);
    return y >> (k - 16);
}

/// libopus's RSHIFT_ROUND64(a * b, s) for s >= 17.
pub fn mulRound(a: i32, b: i32, comptime s: u6) Acc {
    return (mulFloor(a, b, s - 1) + 1) >> 1;
}

/// The same with a run-time shift (17 <= s <= 47).
pub fn mulRoundVar(a: i32, b: i32, s: u6) Acc {
    std.debug.assert(s >= 17);
    return ((mulFloor(a, b, 16) >> (s - 17)) + 1) >> 1;
}

/// silk_SMULWB: floor(a * (i16)b / 2^16), two partial products.
pub fn smulwb(a: i32, b: i32) i32 {
    const b16: i16 = @truncate(b);
    const hi = fx.mul(fx.w(a >> 16), b16);
    const lo = fx.mul(fx.w(a & 0xffff), b16) >> 16;
    return @truncate(hi + lo);
}

pub fn smlawb(acc: i32, a: i32, b: i32) i32 {
    return acc +% smulwb(a, b);
}

/// silk_SMULWW: floor(a * b / 2^16).
pub fn smulww(a: i32, b: i32) i32 {
    return @truncate(mulFloor(a, b, 16));
}

pub fn smlaww(acc: i32, a: i32, b: i32) i32 {
    return acc +% smulww(a, b);
}

/// silk_SMMUL: floor(a * b / 2^32).
pub fn smmul(a: i32, b: i32) i32 {
    return @truncate(mulFloor(a, b, 32));
}

/// silk_RSHIFT_ROUND.
pub fn rshiftRound(a: i32, comptime s: u5) i32 {
    if (s == 1) return (a >> 1) + (a & 1);
    return ((a >> (s - 1)) + 1) >> 1;
}

pub fn sat16(a: i32) i16 {
    return @intCast(std.math.clamp(a, -32768, 32767));
}

pub fn addSat32(a: i32, b: i32) i32 {
    return @intCast(std.math.clamp(@as(Acc, a) + b, std.math.minInt(i32), std.math.maxInt(i32)));
}

pub fn subSat32(a: i32, b: i32) i32 {
    return @intCast(std.math.clamp(@as(Acc, a) - b, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// 32 / 16 truncating division (silk_DIV32_16), restoring steps.
pub fn div32(a: i32, b: i32) i32 {
    const neg = (a < 0) != (b < 0);
    const q: i32 = @intCast(@import("../range.zig").udiv(@abs(a), @abs(b)));
    return if (neg) -q else q;
}

/// silk_INVERSE32_varQ: about 2^qres / b, as libopus computes it (a 32 / 16 division and one
/// refinement).
pub fn inverse32VarQ(b: i32, qres: i32) i32 {
    const b_headrm: i32 = @as(i32, @clz(@abs(b))) - 1;
    const b_nrm: i32 = b << @intCast(b_headrm);
    const b_inv = div32(std.math.maxInt(i32) >> 2, b_nrm >> 16);
    var result: i32 = b_inv << 16;
    const err: u32 = @bitCast((@as(i32, 1) << 29) -% smulwb(b_nrm, b_inv));
    const err_q32: i32 = @bitCast(err << 3);
    result = smlaww(result, err_q32, b_inv);
    const lshift = 61 - b_headrm - qres;
    if (lshift <= 0) {
        const sh: u5 = @intCast(-lshift);
        const lo = @as(i32, std.math.minInt(i32)) >> sh;
        const hi = @as(i32, std.math.maxInt(i32)) >> sh;
        return std.math.clamp(result, lo, hi) << sh;
    }
    if (lshift < 32) return result >> @intCast(lshift);
    return 0;
}

const testing = std.testing;

test "two-word products are exact" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..20000) |_| {
        const a = r.int(i32);
        const b = r.int(i32);
        const p: i64 = @as(i64, a) * b;
        try testing.expectEqual(p >> 16, @as(i64, mulFloor(a, b, 16)));
        try testing.expectEqual(p >> 32, @as(i64, mulFloor(a, b, 32)));
        try testing.expectEqual(((p >> 30) + 1) >> 1, @as(i64, mulRound(a, b, 31)));
        const b16: i64 = @as(i16, @truncate(b));
        try testing.expectEqual(@as(i32, @truncate((@as(i64, a) * b16) >> 16)), smulwb(a, b));
    }
}
