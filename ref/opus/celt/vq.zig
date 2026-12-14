//! Pulse vectors to unit-norm band shapes (RFC 6716 §4.3.4.2 to §4.3.4.4), after libopus
//! celt/vq.c: the gain that normalises the decoded pulses, the spreading rotation, the collapse
//! mask, and renormalise_vector for folded bands. Shapes are Q14 (NORM_SCALING) in words.
const std = @import("std");
const fx = @import("../fx.zig");
const m = @import("../mathops.zig");
const range = @import("../range.zig");
const cwrs = @import("cwrs.zig");

const Word = fx.Word;
const Acc = fx.Acc;

pub const spread_none = 0;
pub const spread_light = 1;
pub const spread_normal = 2;
pub const spread_aggressive = 3;

fn rotation1(x: []Word, stride: usize, c: Word, s: Word) void {
    const len = x.len;
    const ms = -s;
    if (len > stride) {
        for (0..len - stride) |i| {
            const x1 = x[i];
            const x2 = x[i + stride];
            x[i + stride] = fx.w(fx.pshr(fx.mul(c, x2) + fx.mul(s, x1), 15));
            x[i] = fx.w(fx.pshr(fx.mul(c, x1) + fx.mul(ms, x2), 15));
        }
    }
    if (len >= 2 * stride + 1) {
        var i: usize = len - 2 * stride;
        while (i > 0) {
            i -= 1;
            const x1 = x[i];
            const x2 = x[i + stride];
            x[i + stride] = fx.w(fx.pshr(fx.mul(c, x2) + fx.mul(s, x1), 15));
            x[i] = fx.w(fx.pshr(fx.mul(c, x1) + fx.mul(ms, x2), 15));
        }
    }
}

/// The spreading rotation (dir -1 in the decoder) over `stride` interleaved blocks.
pub fn expRotation(x: []Word, dir: i32, stride: usize, k: usize, spread: u32) void {
    const factors = [3]i32{ 15, 10, 5 };
    const len_all = x.len;
    if (2 * k >= len_all or spread == spread_none) return;
    const factor = factors[spread - 1];
    const lenw: Acc = @intCast(len_all);
    const gain: Word = fx.w(m.div(32767 * lenw, lenw + factor * @as(Acc, @intCast(k))));
    const theta: Word = fx.mulQ15(gain, gain) >> 1;
    const c = m.cosNorm(theta);
    const s = m.cosNorm(32767 - theta);
    var stride2: usize = 0;
    if (len_all >= 8 * stride) {
        stride2 = 1;
        while ((stride2 * stride2 + stride2) * stride + (stride >> 2) < len_all) stride2 += 1;
    }
    const len = len_all / stride; // stride is a power of two: a shift
    for (0..stride) |i| {
        const xs = x[i * len .. (i + 1) * len];
        if (dir < 0) {
            if (stride2 != 0) rotation1(xs, stride2, s, c);
            rotation1(xs, 1, c, s);
        } else {
            rotation1(xs, 1, c, -s);
            if (stride2 != 0) rotation1(xs, stride2, s, -c);
        }
    }
}

/// x = gain * iy / |iy|.
fn normaliseResidual(iy: []const i32, x: []Word, ryy: Acc, gain: Word) void {
    const k = fx.ilog2(ryy) >> 1;
    const tt = fx.shr(ryy, 2 * (k - 7));
    const g = fx.mulP15(m.rsqrtNorm(tt), gain);
    for (x, iy) |*o, v| o.* = fx.w(fx.pshr(fx.mul(g, fx.w(v)), @intCast(k + 1)));
}

fn collapseMask(iy: []const i32, b: usize) u32 {
    if (b <= 1) return 1;
    const n0 = iy.len / b; // b is a power of two
    var mask: u32 = 0;
    for (0..b) |i| {
        var tmp: i32 = 0;
        for (iy[i * n0 .. (i + 1) * n0]) |v| tmp |= v;
        if (tmp != 0) mask |= @as(u32, 1) << @intCast(i);
    }
    return mask;
}

/// Decodes K pulses into x (x.len = N >= 2): the band's shape at `gain`. Returns the collapse mask.
pub fn unquant(x: []Word, k: usize, spread: u32, b: usize, dec: *range.Decoder, gain: Word) u32 {
    var iy_buf: [176]i32 = undefined;
    const iy = iy_buf[0..x.len];
    const ryy = cwrs.decode(iy, k, dec);
    normaliseResidual(iy, x, ryy, gain);
    expRotation(x, -1, b, k, spread);
    return collapseMask(iy, b);
}

pub fn innerProd(a: []const Word, b: []const Word) Acc {
    var s: Acc = 0;
    for (a, b) |x, y| s += fx.mul(x, y);
    return s;
}

pub fn renormalise(x: []Word, gain: Word) void {
    const e: Acc = 1 + innerProd(x, x);
    const k = fx.ilog2(e) >> 1;
    const tt = fx.shr(e, 2 * (k - 7));
    const g = fx.mulP15(m.rsqrtNorm(tt), gain);
    for (x) |*v| v.* = fx.w(fx.pshr(fx.mul(g, v.*), @intCast(k + 1)));
}
