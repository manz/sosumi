//! Band shapes (RFC 6716 §4.3.4), after libopus celt/bands.c, decoder side: the recursive
//! split of a band into halves by an angle, stereo mid/side and intensity, time-frequency
//! changes (Haar steps and Hadamard reordering), folding from lower bands, anti-collapse
//! noise, and denormalisation to MDCT coefficients.
//!
//! Shapes are Q14 words, as libopus keeps them in 16 bits; the angle and the allocation are
//! the bit-exact integer paths of the reference. Buffers per frame: the shapes X (2 x 960
//! words), the folding copy `norm` (2 x 8 x 78 words), a pulse vector (176 ints).
const std = @import("std");
const t = @import("tables.zig");
const fx = @import("../fx.zig");
const m = @import("../mathops.zig");
const range = @import("../range.zig");
const rate = @import("rate.zig");
const vq = @import("vq.zig");

const Word = fx.Word;
const Acc = fx.Acc;
const bitres = range.bitres;
const q15one: Word = 32767;
const norm_scaling: Word = 16384;
const nb = t.nb_ebands;

pub fn lcgRand(seed: u32) u32 {
    return 1664525 *% seed +% 1013904223;
}

const Ctx = struct {
    dec: *range.Decoder,
    i: usize,
    intensity: i32,
    spread: u32,
    tf_change: i32,
    remaining_bits: i32,
    seed: u32,
    disable_inv: bool,
    avoid_split_noise: bool,
};

const Split = struct {
    inv: bool,
    imid: i32,
    iside: i32,
    delta: i32,
    itheta: i32,
    qalloc: i32,
};

fn computeQn(n: i32, b: i32, offset: i32, pulse_cap: i32, stereo: bool) i32 {
    const exp2_table8 = [8]i32{ 16384, 17866, 19483, 21247, 23170, 25267, 27554, 30048 };
    var n2 = 2 * n - 1;
    if (stereo and n == 2) n2 -= 1;
    var qb = rate.sudiv(b + n2 * offset, n2);
    qb = @min(b - pulse_cap - (4 << bitres), qb);
    qb = @min(8 << bitres, qb);
    if (qb < (1 << bitres >> 1)) return 1;
    const qn = exp2_table8[@intCast(qb & 7)] >> @intCast(14 - (qb >> bitres));
    return (qn + 1) >> 1 << 1;
}

fn computeTheta(ctx: *Ctx, n: i32, b: *i32, bb: u5, b0: i32, lm: i32, stereo: bool, fill: *u32) Split {
    const dec = ctx.dec;
    const pulse_cap: i32 = t.log_n[ctx.i] + lm * (1 << bitres);
    const offset = (pulse_cap >> 1) - (if (stereo and n == 2) @as(i32, 16) else 4);
    var qn = computeQn(n, b.*, offset, pulse_cap, stereo);
    if (stereo and ctx.i >= ctx.intensity) qn = 1;
    const tell: i32 = @intCast(dec.tellFrac());
    var itheta: i32 = 0;
    var inv = false;
    if (qn != 1) {
        if (stereo and n > 2) {
            const p0 = 3;
            const x0 = @divTrunc(qn, 2);
            const ft: u32 = @intCast(p0 * (x0 + 1) + x0);
            const fs: i32 = @intCast(dec.decode(ft));
            // fs / 3 for fs < 3 (qn / 2 + 1) <= 3 * 129: (fs * 43691) >> 17 is exact there
            const x: i32 = if (fs < (x0 + 1) * p0) (fs * 43691) >> 17 else x0 + 1 + (fs - (x0 + 1) * p0);
            const fl: i32 = if (x <= x0) p0 * x else (x - 1 - x0) + (x0 + 1) * p0;
            const fh: i32 = if (x <= x0) p0 * (x + 1) else (x - x0) + (x0 + 1) * p0;
            dec.update(@intCast(fl), @intCast(fh), ft);
            itheta = x;
        } else if (b0 > 1 or stereo) {
            itheta = @intCast(dec.uint(@intCast(qn + 1)));
        } else {
            const half = qn >> 1;
            const ft: i32 = (half + 1) * (half + 1);
            const fm: i32 = @intCast(dec.decode(@intCast(ft)));
            var fl: i32 = undefined;
            var fs: i32 = undefined;
            if (fm < (half * (half + 1) >> 1)) {
                itheta = @intCast((m.isqrt32(@intCast(8 * fm + 1)) - 1) >> 1);
                fs = itheta + 1;
                fl = itheta * (itheta + 1) >> 1;
            } else {
                itheta = (2 * (qn + 1) - @as(i32, @intCast(m.isqrt32(@intCast(8 * (ft - fm - 1) + 1))))) >> 1;
                fs = qn + 1 - itheta;
                fl = ft - ((qn + 1 - itheta) * (qn + 2 - itheta) >> 1);
            }
            dec.update(@intCast(fl), @intCast(fl + fs), @intCast(ft));
        }
        itheta = @intCast(range.udiv(@intCast(itheta * 16384), @intCast(qn)));
    } else if (stereo) {
        if (b.* > 2 << bitres and ctx.remaining_bits > 2 << bitres) {
            inv = dec.bitLogp(2);
        }
        if (ctx.disable_inv) inv = false;
        itheta = 0;
    }
    const qalloc = @as(i32, @intCast(dec.tellFrac())) - tell;
    b.* -= qalloc;
    var s: Split = .{ .inv = inv, .imid = 0, .iside = 0, .delta = 0, .itheta = itheta, .qalloc = qalloc };
    const lowmask = (@as(u32, 1) << bb) - 1;
    if (itheta == 0) {
        s.imid = 32767;
        s.iside = 0;
        fill.* &= lowmask;
        s.delta = -16384;
    } else if (itheta == 16384) {
        s.imid = 0;
        s.iside = 32767;
        fill.* &= lowmask << bb;
        s.delta = 16384;
    } else {
        s.imid = m.bitexactCos(itheta);
        s.iside = m.bitexactCos(16384 - itheta);
        s.delta = (16384 + ((n - 1) << 7) * m.bitexactLog2tan(s.iside, s.imid)) >> 15;
    }
    return s;
}

fn quantBandN1(ctx: *Ctx, x: []Word, y: ?[]Word, lowband_out: ?[]Word) u32 {
    const chans = [2]?[]Word{ x, y };
    for (chans) |ch| {
        const v = ch orelse break;
        var sign = false;
        if (ctx.remaining_bits >= 1 << bitres) {
            sign = ctx.dec.bits(1) != 0;
            ctx.remaining_bits -= 1 << bitres;
        }
        v[0] = if (sign) -norm_scaling else norm_scaling;
    }
    if (lowband_out) |lo| lo[0] = x[0] >> 4;
    return 1;
}

fn quantPartition(ctx: *Ctx, x: []Word, b_in: i32, bb_in: u5, lowband: ?[]Word, lm_in: i32, gain: Word, fill_in: u32) u32 {
    var n: usize = x.len;
    var b = b_in;
    var bb = bb_in;
    var lm = lm_in;
    var fill = fill_in;
    const b0 = bb;
    const cache = t.cache_bits[@intCast(t.cache_index[@as(usize, @intCast(lm + 1)) * nb + ctx.i])..];
    if (lm != -1 and b > @as(i32, cache[cache[0]]) + 12 and n > 2) {
        n >>= 1;
        const xs = x[0..n];
        const ys = x[n .. 2 * n];
        lm -= 1;
        if (bb == 1) fill = (fill & 1) | (fill << 1);
        bb = (bb + 1) >> 1;
        const s = computeTheta(ctx, @intCast(n), &b, bb, b0, lm, false, &fill);
        const mid: Word = fx.w(s.imid);
        const side: Word = fx.w(s.iside);
        var delta = s.delta;
        if (b0 > 1 and (s.itheta & 0x3fff) != 0) {
            if (s.itheta > 8192) {
                delta -= delta >> @intCast(4 - lm);
            } else {
                delta = @min(0, delta + (@as(i32, @intCast(n)) << bitres >> @intCast(5 - lm)));
            }
        }
        var mbits: i32 = @max(0, @min(b, @divTrunc(b - delta, 2)));
        var sbits = b - mbits;
        ctx.remaining_bits -= s.qalloc;
        const next_lowband2: ?[]Word = if (lowband) |lo| lo[n..] else null;
        var rebalance = ctx.remaining_bits;
        var cm: u32 = undefined;
        const shift_cm: u5 = @intCast(b0 >> 1);
        if (mbits >= sbits) {
            cm = quantPartition(ctx, xs, mbits, bb, lowband, lm, fx.mulP15(gain, mid), fill);
            rebalance = mbits - (rebalance - ctx.remaining_bits);
            if (rebalance > 3 << bitres and s.itheta != 0) sbits += rebalance - (3 << bitres);
            cm |= quantPartition(ctx, ys, sbits, bb, next_lowband2, lm, fx.mulP15(gain, side), fill >> bb) << shift_cm;
        } else {
            cm = quantPartition(ctx, ys, sbits, bb, next_lowband2, lm, fx.mulP15(gain, side), fill >> bb) << shift_cm;
            rebalance = sbits - (rebalance - ctx.remaining_bits);
            if (rebalance > 3 << bitres and s.itheta != 16384) mbits += rebalance - (3 << bitres);
            cm |= quantPartition(ctx, xs, mbits, bb, lowband, lm, fx.mulP15(gain, mid), fill);
        }
        return cm;
    }
    // no split
    var q = rate.bits2pulses(ctx.i, lm, b);
    var curr_bits = rate.pulses2bits(ctx.i, lm, q);
    ctx.remaining_bits -= curr_bits;
    while (ctx.remaining_bits < 0 and q > 0) {
        ctx.remaining_bits += curr_bits;
        q -= 1;
        curr_bits = rate.pulses2bits(ctx.i, lm, q);
        ctx.remaining_bits -= curr_bits;
    }
    if (q != 0) {
        const k = rate.getPulses(q);
        return vq.unquant(x, @intCast(k), ctx.spread, bb, ctx.dec, gain);
    }
    const cm_mask: u32 = @intCast((@as(u64, 1) << bb) - 1);
    fill &= cm_mask;
    if (fill == 0) {
        @memset(x, 0);
        return 0;
    }
    var cm: u32 = undefined;
    if (lowband) |lo| {
        for (x, 0..) |*v, j| {
            ctx.seed = lcgRand(ctx.seed);
            const tmp: Word = if (ctx.seed & 0x8000 != 0) 4 else -4; // 1/256 in Q10
            v.* = lo[j] + tmp;
        }
        cm = fill;
    } else {
        for (x) |*v| {
            ctx.seed = lcgRand(ctx.seed);
            v.* = fx.w(@as(i32, @bitCast(ctx.seed)) >> 20);
        }
        cm = cm_mask;
    }
    vq.renormalise(x, gain);
    return cm;
}

const ordery_table = [_]u8{ 1, 0, 3, 0, 2, 1, 7, 0, 4, 3, 6, 1, 5, 2, 15, 0, 8, 7, 12, 3, 11, 4, 14, 1, 9, 6, 13, 2, 10, 5 };

fn deinterleaveHadamard(x: []Word, n0: usize, stride: usize, hadamard: bool) void {
    var tmp: [176]Word = undefined;
    const n = n0 * stride;
    for (0..stride) |i| {
        const dst = if (hadamard) ordery_table[stride - 2 + i] else i;
        for (0..n0) |j| tmp[dst * n0 + j] = x[j * stride + i];
    }
    @memcpy(x[0..n], tmp[0..n]);
}

fn interleaveHadamard(x: []Word, n0: usize, stride: usize, hadamard: bool) void {
    var tmp: [176]Word = undefined;
    const n = n0 * stride;
    for (0..stride) |i| {
        const src = if (hadamard) ordery_table[stride - 2 + i] else i;
        for (0..n0) |j| tmp[j * stride + i] = x[src * n0 + j];
    }
    @memcpy(x[0..n], tmp[0..n]);
}

pub fn haar1(x: []Word, n0_in: usize, stride: usize) void {
    const n0 = n0_in >> 1;
    const c: Word = 23170; // 1/sqrt(2), Q15
    for (0..stride) |i| for (0..n0) |j| {
        const tmp1 = fx.mul(c, x[stride * 2 * j + i]);
        const tmp2 = fx.mul(c, x[stride * (2 * j + 1) + i]);
        x[stride * 2 * j + i] = fx.w(fx.pshr(tmp1 + tmp2, 15));
        x[stride * (2 * j + 1) + i] = fx.w(fx.pshr(tmp1 - tmp2, 15));
    };
}

fn quantBand(ctx: *Ctx, x: []Word, b: i32, bb_in: u5, lowband_in: ?[]Word, lm: i32, lowband_out: ?[]Word, gain: Word, lowband_scratch: ?[]Word, fill_in: u32) u32 {
    const n = x.len;
    const n0 = n;
    var bb = bb_in;
    var b0 = bb;
    var fill = fill_in;
    var lowband = lowband_in;
    var time_divide: u5 = 0;
    var recombine: u5 = 0;
    const long_blocks = b0 == 1;
    var tf_change = ctx.tf_change;
    var n_b = n >> @intCast(@ctz(@as(u32, bb))); // bb is a power of two
    if (n == 1) return quantBandN1(ctx, x, null, lowband_out);
    if (tf_change > 0) recombine = @intCast(tf_change);
    if (lowband_scratch) |sc| if (lowband) |lo| {
        if (recombine != 0 or ((n_b & 1) == 0 and tf_change < 0) or b0 > 1) {
            @memcpy(sc[0..n], lo[0..n]);
            lowband = sc[0..n];
        }
    };
    const bit_interleave = [16]u8{ 0, 1, 1, 1, 2, 3, 3, 3, 2, 3, 3, 3, 2, 3, 3, 3 };
    for (0..recombine) |k| {
        if (lowband) |lo| haar1(lo, n >> @intCast(k), @as(usize, 1) << @intCast(k));
        fill = bit_interleave[fill & 0xF] | @as(u32, bit_interleave[fill >> 4]) << 2;
    }
    bb >>= @intCast(recombine);
    n_b <<= recombine;
    while ((n_b & 1) == 0 and tf_change < 0) {
        if (lowband) |lo| haar1(lo, n_b, bb);
        fill |= fill << bb;
        bb <<= 1;
        n_b >>= 1;
        time_divide += 1;
        tf_change += 1;
    }
    b0 = bb;
    const n_b0 = n_b;
    if (b0 > 1) {
        if (lowband) |lo| deinterleaveHadamard(lo, n_b >> recombine, @as(usize, b0) << recombine, long_blocks);
    }
    var cm = quantPartition(ctx, x, b, bb, lowband, lm, gain, fill);
    if (b0 > 1) interleaveHadamard(x, n_b >> recombine, @as(usize, b0) << recombine, long_blocks);
    n_b = n_b0;
    bb = b0;
    for (0..time_divide) |_| {
        bb >>= 1;
        n_b <<= 1;
        cm |= cm >> bb;
        haar1(x, n_b, bb);
    }
    const bit_deinterleave = [16]u8{ 0x00, 0x03, 0x0C, 0x0F, 0x30, 0x33, 0x3C, 0x3F, 0xC0, 0xC3, 0xCC, 0xCF, 0xF0, 0xF3, 0xFC, 0xFF };
    for (0..recombine) |k| {
        cm = bit_deinterleave[cm];
        haar1(x, n0 >> @intCast(k), @as(usize, 1) << @intCast(k));
    }
    bb <<= @intCast(recombine);
    if (lowband_out) |lo| {
        const nn: Word = fx.w(m.sqrt(@as(Acc, @intCast(n0)) << 22));
        for (0..n0) |j| lo[j] = fx.mulQ15(nn, x[j]);
    }
    cm &= (@as(u32, 1) << bb) - 1;
    return cm;
}

pub fn stereoMerge(x: []Word, y: []Word, mid: Word) void {
    const n = x.len;
    var xp: Acc = 0;
    var side: Acc = 0;
    for (0..n) |j| {
        xp += fx.mul(y[j], x[j]);
        side += fx.mul(y[j], y[j]);
    }
    // MULT16_32_Q15(mid, xp): xp (|xp| < 2^29) split into a high word and 15 low bits
    xp = fx.mul(mid, fx.w(xp >> 15)) + (fx.mul(mid, fx.w(xp & 0x7fff)) >> 15);
    const mid2: Word = mid >> 1;
    const el = fx.mul(mid2, mid2) + side - 2 * xp;
    const er = fx.mul(mid2, mid2) + side + 2 * xp;
    const thresh: Acc = 161061; // QCONST32(6e-4, 28)
    if (er < thresh or el < thresh) {
        @memcpy(y, x);
        return;
    }
    var kl = fx.ilog2(el) >> 1;
    var kr = fx.ilog2(er) >> 1;
    const lgain = m.rsqrtNorm(fx.shr(el, (kl - 7) << 1));
    const rgain = m.rsqrtNorm(fx.shr(er, (kr - 7) << 1));
    if (kl < 7) kl = 7;
    if (kr < 7) kr = 7;
    for (0..n) |j| {
        const l = fx.mulP15(mid, x[j]);
        const r = y[j];
        x[j] = fx.w(fx.pshr(fx.mul(lgain, l - r), @intCast(kl + 1)));
        y[j] = fx.w(fx.pshr(fx.mul(rgain, l + r), @intCast(kr + 1)));
    }
}

fn quantBandStereo(ctx: *Ctx, x: []Word, y: []Word, b_in: i32, bb: u5, lowband: ?[]Word, lm: i32, lowband_out: ?[]Word, lowband_scratch: ?[]Word, fill_in: u32) u32 {
    const n = x.len;
    var b = b_in;
    var fill = fill_in;
    if (n == 1) return quantBandN1(ctx, x, y, lowband_out);
    const orig_fill = fill;
    const s = computeTheta(ctx, @intCast(n), &b, bb, bb, lm, true, &fill);
    const mid: Word = fx.w(s.imid);
    const side: Word = fx.w(s.iside);
    var cm: u32 = undefined;
    if (n == 2) {
        var mbits = b;
        var sbits: i32 = 0;
        if (s.itheta != 0 and s.itheta != 16384) sbits = 1 << bitres;
        mbits -= sbits;
        const c = s.itheta > 8192;
        ctx.remaining_bits -= s.qalloc + sbits;
        const x2 = if (c) y else x;
        const y2 = if (c) x else y;
        var sign: Word = 0;
        if (sbits != 0) sign = @intCast(ctx.dec.bits(1));
        sign = 1 - 2 * sign;
        cm = quantBand(ctx, x2, mbits, bb, lowband, lm, lowband_out, q15one, lowband_scratch, orig_fill);
        y2[0] = -sign * x2[1];
        y2[1] = sign * x2[0];
        x[0] = fx.mulQ15(mid, x[0]);
        x[1] = fx.mulQ15(mid, x[1]);
        y[0] = fx.mulQ15(side, y[0]);
        y[1] = fx.mulQ15(side, y[1]);
        var tmp = x[0];
        x[0] = tmp - y[0];
        y[0] = tmp + y[0];
        tmp = x[1];
        x[1] = tmp - y[1];
        y[1] = tmp + y[1];
    } else {
        var mbits: i32 = @max(0, @min(b, @divTrunc(b - s.delta, 2)));
        var sbits = b - mbits;
        ctx.remaining_bits -= s.qalloc;
        var rebalance = ctx.remaining_bits;
        if (mbits >= sbits) {
            cm = quantBand(ctx, x, mbits, bb, lowband, lm, lowband_out, q15one, lowband_scratch, fill);
            rebalance = mbits - (rebalance - ctx.remaining_bits);
            if (rebalance > 3 << bitres and s.itheta != 0) sbits += rebalance - (3 << bitres);
            cm |= quantBand(ctx, y, sbits, bb, null, lm, null, side, null, fill >> bb);
        } else {
            cm = quantBand(ctx, y, sbits, bb, null, lm, null, side, null, fill >> bb);
            rebalance = sbits - (rebalance - ctx.remaining_bits);
            if (rebalance > 3 << bitres and s.itheta != 16384) mbits += rebalance - (3 << bitres);
            cm |= quantBand(ctx, x, mbits, bb, lowband, lm, lowband_out, q15one, lowband_scratch, fill);
        }
    }
    if (n != 2) stereoMerge(x, y, mid);
    if (s.inv) {
        for (y) |*v| v.* = -v.*;
    }
    return cm;
}

pub const QuantArgs = struct {
    start: usize,
    end: usize,
    /// X for channel 0; Y (channel 1) when stereo.
    x: []Word,
    y: ?[]Word,
    collapse_masks: []u8,
    pulses: *const [nb]i32,
    short_blocks: bool,
    spread: u32,
    dual_stereo: bool,
    intensity: i32,
    tf_res: *const [nb]i32,
    total_bits: i32,
    balance: i32,
    lm: u2,
    coded_bands: i32,
    disable_inv: bool,
};

/// quant_all_bands, decoder side. `seed` is the frame's range state (st->rng) and comes back
/// advanced by the folding noise.
pub fn quantAll(a: QuantArgs, dec: *range.Decoder, seed: *u32) void {
    const eb = t.ebands;
    const mm: usize = @as(usize, 1) << a.lm;
    const bb: u5 = if (a.short_blocks) @intCast(mm) else 1;
    const c: usize = if (a.y != null) 2 else 1;
    const norm_offset = mm * @as(usize, @intCast(eb[a.start]));
    var norm_buf: [2 * 8 * 78]Word = undefined;
    const norm_len = mm * @as(usize, @intCast(eb[nb - 1])) - norm_offset;
    const norm = norm_buf[0..norm_len];
    const norm2 = norm_buf[norm_len .. 2 * norm_len];
    var lowband_scratch: ?[]Word = a.x[mm * @as(usize, @intCast(eb[nb - 1])) .. mm * @as(usize, @intCast(eb[nb]))];
    var lowband_offset: usize = 0;
    var update_lowband = true;
    var dual_stereo = a.dual_stereo;
    var balance = a.balance;
    var ctx: Ctx = .{
        .dec = dec,
        .i = 0,
        .intensity = a.intensity,
        .spread = a.spread,
        .tf_change = 0,
        .remaining_bits = 0,
        .seed = seed.*,
        .disable_inv = a.disable_inv,
        .avoid_split_noise = bb > 1,
    };
    for (a.start..a.end) |i| {
        ctx.i = i;
        const last = i == a.end - 1;
        const lo_i = mm * @as(usize, @intCast(eb[i]));
        const hi_i = mm * @as(usize, @intCast(eb[i + 1]));
        var x = a.x[lo_i..hi_i];
        var y: ?[]Word = if (a.y) |yy| yy[lo_i..hi_i] else null;
        const n = hi_i - lo_i;
        const tell: i32 = @intCast(dec.tellFrac());
        if (i != a.start) balance -= tell;
        const remaining_bits = a.total_bits - tell - 1;
        ctx.remaining_bits = remaining_bits;
        var b: i32 = 0;
        if (i <= a.coded_bands - 1) {
            const curr_balance = rate.sudiv(balance, @min(3, a.coded_bands - @as(i32, @intCast(i))));
            b = @max(0, @min(16383, @min(remaining_bits + 1, a.pulses[i] + curr_balance)));
        }
        if ((lo_i >= n + mm * @as(usize, @intCast(eb[a.start])) or i == a.start + 1) and (update_lowband or lowband_offset == 0))
            lowband_offset = i;
        if (i == a.start + 1) {
            // special_hybrid_folding: duplicate enough of the first band to fold the second
            const n1 = mm * @as(usize, @intCast(eb[a.start + 1] - eb[a.start]));
            const n2 = mm * @as(usize, @intCast(eb[a.start + 2] - eb[a.start + 1]));
            if (n2 > n1) {
                std.mem.copyForwards(Word, norm[n1..n2], norm[2 * n1 - n2 .. n1]);
                if (dual_stereo) std.mem.copyForwards(Word, norm2[n1..n2], norm2[2 * n1 - n2 .. n1]);
            }
        }
        const tf_change = a.tf_res[i];
        ctx.tf_change = tf_change;
        if (i >= nb) {
            x = norm[0..n];
            if (y != null) y = norm[0..n];
            lowband_scratch = null;
        }
        if (last) lowband_scratch = null;
        var effective_lowband: ?usize = null;
        var x_cm: u32 = undefined;
        var y_cm: u32 = undefined;
        if (lowband_offset != 0 and (a.spread != vq.spread_aggressive or bb > 1 or tf_change < 0)) {
            const lb: usize = @intCast(@max(0, @as(i32, @intCast(mm * @as(usize, @intCast(eb[lowband_offset])))) - @as(i32, @intCast(norm_offset)) - @as(i32, @intCast(n))));
            effective_lowband = lb;
            var fold_start = lowband_offset;
            while (true) {
                fold_start -= 1;
                if (mm * @as(usize, @intCast(eb[fold_start])) <= lb + norm_offset) break;
            }
            var fold_end = lowband_offset - 1;
            while (true) {
                fold_end += 1;
                if (!(fold_end < i and mm * @as(usize, @intCast(eb[fold_end])) < lb + norm_offset + n)) break;
            }
            x_cm = 0;
            y_cm = 0;
            var fi = fold_start;
            while (true) {
                x_cm |= a.collapse_masks[fi * c];
                y_cm |= a.collapse_masks[fi * c + c - 1];
                fi += 1;
                if (fi >= fold_end) break;
            }
        } else {
            x_cm = (@as(u32, 1) << bb) - 1;
            y_cm = x_cm;
        }
        const out_at = lo_i - norm_offset;
        if (dual_stereo and i == a.intensity) {
            dual_stereo = false;
            for (0..out_at) |j| norm[j] = fx.w((@as(Acc, norm[j]) + norm2[j]) >> 1);
        }
        const lb1: ?[]Word = if (effective_lowband) |e| norm[e..] else null;
        const lo_out1: ?[]Word = if (last) null else norm[out_at .. out_at + n];
        if (dual_stereo) {
            const lb2: ?[]Word = if (effective_lowband) |e| norm2[e..] else null;
            const lo_out2: ?[]Word = if (last) null else norm2[out_at .. out_at + n];
            x_cm = quantBand(&ctx, x, @divTrunc(b, 2), bb, lb1, a.lm, lo_out1, q15one, lowband_scratch, x_cm);
            y_cm = quantBand(&ctx, y.?, @divTrunc(b, 2), bb, lb2, a.lm, lo_out2, q15one, lowband_scratch, y_cm);
        } else {
            if (y) |yy| {
                x_cm = quantBandStereo(&ctx, x, yy, b, bb, lb1, a.lm, lo_out1, lowband_scratch, x_cm | y_cm);
            } else {
                x_cm = quantBand(&ctx, x, b, bb, lb1, a.lm, lo_out1, q15one, lowband_scratch, x_cm | y_cm);
            }
            y_cm = x_cm;
        }
        a.collapse_masks[i * c] = @truncate(x_cm);
        a.collapse_masks[i * c + c - 1] = @truncate(y_cm);
        balance += a.pulses[i] + tell;
        update_lowband = b > @as(i32, @intCast(n)) << bitres;
        ctx.avoid_split_noise = false;
    }
    seed.* = ctx.seed;
}

/// Anti-collapse noise for transient frames whose short blocks got no pulses (§4.3.5).
pub fn antiCollapse(x_all: []Word, collapse_masks: []const u8, lm: u2, c: usize, size: usize, start: usize, end: usize, log_e: []const Word, prev1: []const Word, prev2: []const Word, pulses: *const [nb]i32, seed_in: u32) void {
    var seed = seed_in;
    for (start..end) |i| {
        const n0: usize = @intCast(t.ebands[i + 1] - t.ebands[i]);
        const depth: i32 = @intCast(range.udiv(@intCast(1 + pulses[i]), @intCast(n0)) >> lm);
        const thresh32 = m.exp2(fx.w(-(depth << (10 - bitres)))) >> 1;
        const thresh: Word = fx.w(fx.mulShr(16384, fx.w(@min(32767, thresh32)), 15));
        var tn: Acc = @intCast(n0 << lm);
        const shift: i32 = fx.ilog2(tn) >> 1;
        tn = tn << @intCast((7 - shift) << 1);
        const sqrt_1 = m.rsqrtNorm(tn);
        for (0..c) |ch| {
            var p1 = prev1[ch * nb + i];
            var p2 = prev2[ch * nb + i];
            if (c == 1) {
                p1 = @max(p1, prev1[nb + i]);
                p2 = @max(p2, prev2[nb + i]);
            }
            const ediff: Acc = @max(0, @as(Acc, log_e[ch * nb + i]) - @min(p1, p2));
            var r: Word = undefined;
            if (ediff < 16384) {
                const r32 = m.exp2(fx.w(-ediff)) >> 1;
                r = fx.w(2 * @min(16383, r32));
            } else r = 0;
            if (lm == 3) r = fx.w(fx.mulShr(23170, @min(23169, r), 14));
            r = @min(thresh, r) >> 1;
            r = fx.w(fx.shr(fx.mulShr(sqrt_1, r, 15), shift));
            const xb = x_all[ch * size + (@as(usize, @intCast(t.ebands[i])) << lm) ..][0 .. n0 << lm];
            var renorm = false;
            for (0..@as(usize, 1) << lm) |k| {
                if (collapse_masks[i * c + ch] & (@as(u32, 1) << @intCast(k)) == 0) {
                    for (0..n0) |j| {
                        seed = lcgRand(seed);
                        xb[(j << lm) + k] = if (seed & 0x8000 != 0) r else -r;
                    }
                    renorm = true;
                }
            }
            if (renorm) vq.renormalise(xb, q15one);
        }
    }
}

/// Shapes times band gains: MDCT coefficients as block floating point. Returns the block
/// exponent e: coefficient = freq[j] * 2^e in libopus's Q12 signal units (celt_sig). Each band
/// gets 2^(lg/1024) as celt_exp2_frac's Q15 mantissa g and an integer shift (libopus:
/// freq = x * g >> (16 - (lg >> 10))); here the product (below 2^29) is shifted relative to the
/// loudest band, by 8 more, so the block fits 22 bits.
pub fn denormalise(x: []const Word, freq: []Word, band_log_e: []const Word, start: usize, end: usize, mm: usize, silence: bool) i32 {
    const n = mm * t.short_mdct_size;
    @memset(freq[0..n], 0);
    if (silence) return 0;
    var shifts: [nb]i32 = undefined;
    var gains: [nb]Word = undefined;
    var smin: i32 = 1000;
    for (start..end) |i| {
        const lg: i32 = std.math.clamp(@as(i32, band_log_e[i]) + (@as(i32, t.e_means[i]) << 6), -32768, 32767);
        var shift: i32 = 16 - (lg >> 10);
        var g: Word = undefined;
        if (shift > 31) {
            shift = 0;
            g = 0;
        } else g = m.exp2Frac(fx.w(lg & 1023));
        if (shift <= -2) {
            g = 16384;
            shift = -2;
        }
        shifts[i] = shift;
        gains[i] = g;
        if (g != 0) smin = @min(smin, shift);
    }
    if (smin == 1000) return 0;
    for (start..end) |i| {
        if (gains[i] == 0) continue;
        const rel: i32 = shifts[i] - smin + 8;
        for (mm * @as(usize, @intCast(t.ebands[i]))..mm * @as(usize, @intCast(t.ebands[i + 1]))) |j| {
            freq[j] = fx.w(fx.pshr(fx.mul(x[j], gains[i]), @intCast(@min(rel, 47))));
        }
    }
    return 8 - smin;
}
