//! CELT's fixed-point approximations, after libopus celt/mathops.c, celt/mathops.h and the two
//! bit-exact helpers of celt/bands.c. Polynomials and Newton steps on 16-bit operands: each
//! fits a 24 x 24 product. Wider inputs (a 32-bit energy) arrive as accumulator values and are
//! normalised by a shift first, as libopus does.
const std = @import("std");
const fx = @import("fx.zig");

const Word = fx.Word;
const Acc = fx.Acc;
const mulQ15 = fx.mulQ15;
const mulP15 = fx.mulP15;
const w = fx.w;

/// 1/sqrt(x) for x in [0.25, 1) as Q16 (2^14..2^16), Q14 out.
pub fn rsqrtNorm(x: Acc) Word {
    const n: Word = w(x - 32768);
    const r: Word = 23557 + mulQ15(n, -13490 + mulQ15(n, 6713));
    const r2 = mulQ15(r, r);
    const y: Word = (mulQ15(r2, n) + r2 - 16384) * 2;
    return r + mulQ15(r, mulQ15(y, mulQ15(y, 12288) - 16384));
}

/// sqrt(x): Qx in, Q(x/2) out.
pub fn sqrt(x_in: Acc) Acc {
    const c = [5]Word{ 23175, 11561, -3011, 1699, -664 };
    if (x_in == 0) return 0;
    if (x_in >= 1073741824) return 32767;
    const k: i32 = (fx.ilog2(x_in) >> 1) - 7;
    const x = fx.shr(x_in, 2 * k);
    const n: Word = w(x - 32768);
    const rt: Acc = c[0] + mulQ15(n, c[1] + mulQ15(n, c[2] + mulQ15(n, c[3] + mulQ15(n, c[4]))));
    return fx.shr(rt, 7 - k);
}

fn cosPi2(x: Word) Word {
    const x2 = mulP15(x, x);
    const p: Acc = @as(Acc, 32767 - x2) + mulP15(x2, w(-7651 + @as(Acc, mulP15(x2, w(8277 + @as(Acc, mulP15(-626, x2)))))));
    return w(1 + @min(32766, p));
}

/// cos(pi/2 x), x in Q15 (period 4), Q15 out.
pub fn cosNorm(x_in: Acc) Word {
    var x: Acc = x_in & 0x1ffff;
    if (x > 1 << 16) x = (1 << 17) - x;
    if (x & 0x7fff != 0) {
        if (x < 1 << 15) return cosPi2(w(x));
        return -cosPi2(w(65536 - x));
    }
    if (x & 0xffff != 0) return 0;
    if (x & 0x1ffff != 0) return -32767;
    return 32767;
}

/// 1/x for x > 0 in Q15 as r * 2^-sh, r Q15 in [16384, 32767]: a linear guess and two
/// Newton steps.
pub const Recip = struct { r: Word, sh: i32 };

pub fn rcpParts(x: Acc) Recip {
    std.debug.assert(x > 0);
    const i = fx.ilog2(x);
    const n: Word = w(fx.shr(x, i - 15) - 32768);
    var r: Word = 30840 + mulQ15(-15420, n);
    r = r - mulQ15(r, mulQ15(r, n) + (r - 32768));
    r = r - (1 + mulQ15(r, mulQ15(r, n) + (r - 32768)));
    return .{ .r = r, .sh = i - 16 };
}

/// 1/x, Q15 in, Q16 out (celt_rcp).
pub fn rcp(x: Acc) Acc {
    const p = rcpParts(x);
    return fx.shr(p.r, p.sh);
}

/// a / b (celt_div = a * celt_rcp(b) in Q31), with the reciprocal kept as mantissa and shift
/// so the product stays 24 x 24: a < 2^23 where used.
pub fn div(a: Acc, b: Acc) Acc {
    const p = rcpParts(b);
    return fx.shr(fx.mul(w(a), p.r), 31 + p.sh);
}

/// 2^(x / 1024) - 1 + 1 for the fraction x in [0, 1024): Q14 out ([16384, 32767]).
pub fn exp2Frac(x: Word) Word {
    const frac: Word = x * 16;
    return 16383 + mulQ15(frac, 22804 + mulQ15(frac, 14819 + mulQ15(10204, frac)));
}

/// 2^x for x in Q10, Q16 out.
pub fn exp2(x: Word) Acc {
    const integer: i32 = x >> 10;
    if (integer > 14) return 0x7f000000;
    if (integer < -15) return 0;
    const frac = exp2Frac(w(@as(i32, x) - (integer << 10)));
    return fx.shr(frac, -integer - 2);
}

/// floor(sqrt(v)), exact: one compare and subtract per result bit.
pub fn isqrt32(v_in: u32) u32 {
    var v = v_in;
    var g: u32 = 0;
    var bshift: i32 = @divTrunc(@as(i32, @intCast(32 - @clz(v))) - 1, 2);
    var b: u32 = @as(u32, 1) << @intCast(bshift);
    while (bshift >= 0) {
        const t = ((g << 1) + b) << @intCast(bshift);
        if (t <= v) {
            g += b;
            v -= t;
        }
        b >>= 1;
        bshift -= 1;
    }
    return g;
}

/// FRAC_MUL16: (a * b + 16384) >> 15 on 16-bit integers.
fn fracMul16(a: i32, b: i32) i32 {
    return (16384 + a * b) >> 15;
}

/// The bit-exact cosine of the stereo / split angle (bands.c bitexact_cos): its result sets
/// the bit allocation, so it is integer math, not a signal path.
pub fn bitexactCos(x: i32) i32 {
    const tmp = (4096 + x * x) >> 13;
    var x2: i32 = tmp;
    x2 = (32767 - x2) + fracMul16(x2, -7651 + fracMul16(x2, 8277 + fracMul16(-626, x2)));
    return 1 + x2;
}

pub fn bitexactLog2tan(isin_in: i32, icos_in: i32) i32 {
    const lc: i32 = @intCast(32 - @clz(@as(u32, @intCast(icos_in))));
    const ls: i32 = @intCast(32 - @clz(@as(u32, @intCast(isin_in))));
    const icos = icos_in << @intCast(15 - lc);
    const isin = isin_in << @intCast(15 - ls);
    return (ls - lc) * (1 << 11) + fracMul16(isin, fracMul16(isin, -2597) + 7932) - fracMul16(icos, fracMul16(icos, -2597) + 7932);
}

const testing = std.testing;

test "the approximations track their functions" {
    // rsqrt(0.5) in Q14: 23170
    try testing.expect(@abs(@as(i32, rsqrtNorm(32768)) - 23170) <= 4);
    // sqrt(2^20) = 2^10, Q0 in, Q0 out
    try testing.expect(@abs(sqrt(1 << 20) - 1024) <= 2);
    try testing.expectEqual(@as(Word, 32767), cosNorm(0));
    try testing.expectEqual(@as(Word, 0), cosNorm(1 << 15));
    // rcp(0.5 Q15) = 2.0 Q16
    try testing.expect(@abs(rcp(16384) - 131072) <= 16);
    // 2^1 in Q16
    try testing.expect(@abs(exp2(1024) - 131072) <= 16);
    try testing.expectEqual(@as(u32, 65535), isqrt32(0xFFFFFFFF));
    try testing.expectEqual(@as(u32, 12), isqrt32(150));
    try testing.expect(@abs(div(32767 * 100, 150) - 21844) <= 4);
}
