//! The inverse MDCT (RFC 6716 §4.3.7), after libopus celt/mdct.c clt_mdct_backward and the
//! mixed-radix FFT of celt/kiss_fft.c (radix 2, 3, 4, 5 over N/4 = 60, 120, 240 or 480 points),
//! in block floating point.
//!
//! libopus runs it on 32-bit Q12 signals. Here the words share one exponent per transform:
//! the input is brought to a largest |x| in [2^20, 2^21); before each FFT stage, and before
//! the post-rotation, the block is halved (rounded) until its largest |x| is below 2^20 (2^21
//! for a radix-2 stage, 2^22 for the rotation), which keeps every butterfly output below 2^23
//! (a radix-p output component is at most p sqrt 2 times the largest input). Twiddles and the
//! window are Q23 words computed at compile time from cos and sin (libopus: Q15 tables), each
//! complex product a 48-bit sum of two products rounded once. The rotated output is converted
//! to the signal format (Q6 words: PCM x 64, saturated) and overlap-added with the window in
//! place, as libopus does. Buffers: the N/2-word FFT region inside the output, nothing else.
const std = @import("std");
const t = @import("tables.zig");
const fx = @import("../fx.zig");

const Word = fx.Word;
const Acc = fx.Acc;

/// Signal words: PCM scaled by 2^sig_shift (libopus celt_sig is Q12 in 32 bits).
pub const sig_shift = 6;
/// libopus's SIG_SAT (300000000 in Q12) in Q6.
pub const sig_sat: Acc = 300000000 >> (12 - sig_shift);

fn q23(x: f64) Word {
    const v = @round(x * 8388608.0);
    return @intFromFloat(std.math.clamp(v, -8388607.0, 8388607.0));
}

/// The MDCT window, Q23: sin(pi/2 sin^2(pi/2 (i + 1/2) / overlap)) (modes.c).
pub const window: [t.overlap]Word = blk: {
    @setEvalBranchQuota(100000);
    var wnd: [t.overlap]Word = undefined;
    for (0..t.overlap) |i| {
        const x = std.math.pi / 2.0 * (@as(f64, @floatFromInt(i)) + 0.5) / t.overlap;
        const s = @sin(x);
        wnd[i] = q23(@sin(std.math.pi / 2.0 * s * s));
    }
    break :blk wnd;
};

const Cx = struct { r: Word, i: Word };

/// Complex k of an interleaved word buffer (re at 2k, im at 2k + 1).
inline fn ld(f: []const Word, k: usize) Cx {
    return .{ .r = f[2 * k], .i = f[2 * k + 1] };
}

inline fn st(f: []Word, k: usize, v: Cx) void {
    f[2 * k] = v.r;
    f[2 * k + 1] = v.i;
}

/// exp(-2 pi i k / 480), Q23.
const twiddles: [480]Cx = blk: {
    @setEvalBranchQuota(100000);
    var tw: [480]Cx = undefined;
    for (0..480) |k| {
        const ph = -2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / 480.0;
        tw[k] = .{ .r = q23(@cos(ph)), .i = q23(@sin(ph)) };
    }
    break :blk tw;
};

/// cos(2 pi (i + 1/8) / n) for i < n/2, one table per MDCT size n = 1920 >> shift.
fn trigTable(comptime n: usize) [n / 2]Word {
    @setEvalBranchQuota(1000000);
    var tr: [n / 2]Word = undefined;
    for (0..n / 2) |i| tr[i] = q23(@cos(2.0 * std.math.pi * (@as(f64, @floatFromInt(i)) + 0.125) / @as(f64, @floatFromInt(n))));
    return tr;
}

const trig = [4][]const Word{ &trigTable(1920), &trigTable(960), &trigTable(480), &trigTable(240) };

/// Each FFT size's factors (radix, remaining length), as libopus's static modes list them.
const factor_sets = [4][]const u16{
    &.{ 5, 96, 3, 32, 4, 8, 2, 4, 4, 1 },
    &.{ 5, 48, 3, 16, 4, 4, 4, 1 },
    &.{ 5, 24, 3, 8, 2, 4, 4, 1 },
    &.{ 5, 12, 3, 4, 4, 1 },
};

fn bitrevFill(comptime nfft: usize, f: *[nfft]u16, at: usize, fout_in: usize, fstride: usize, factors: []const u16) void {
    const p = factors[0];
    const mm = factors[1];
    var fout = fout_in;
    var pos = at;
    for (0..p) |j| {
        if (mm == 1) {
            f[pos] = @intCast(fout + j);
        } else {
            bitrevFill(nfft, f, pos, fout, fstride * p, factors[2..]);
            fout += mm;
        }
        pos += fstride;
    }
}

fn bitrevTable(comptime shift: usize) [480 >> shift]u16 {
    @setEvalBranchQuota(1000000);
    const nfft = 480 >> shift;
    var f: [nfft]u16 = undefined;
    bitrevFill(nfft, &f, 0, 0, 1, factor_sets[shift]);
    return f;
}

const bitrev = [4][]const u16{ &bitrevTable(0), &bitrevTable(1), &bitrevTable(2), &bitrevTable(3) };

/// round(sum of two products / 2^23)
inline fn dot(a: Word, b: Word, c: Word, d: Word) Word {
    return fx.sat(fx.pshr(fx.mul(a, b) + fx.mul(c, d), 23));
}

inline fn smul(a: Word, b: Word) Word {
    return fx.w(fx.pshr(fx.mul(a, b), 23));
}

inline fn cmul(a: Cx, b: Cx) Cx {
    return .{ .r = dot(a.r, b.r, -a.i, b.i), .i = dot(a.r, b.i, a.i, b.r) };
}

inline fn cadd(a: Cx, b: Cx) Cx {
    return .{ .r = a.r + b.r, .i = a.i + b.i };
}

inline fn csub(a: Cx, b: Cx) Cx {
    return .{ .r = a.r - b.r, .i = a.i - b.i };
}

/// Halves (rounded) the block until its largest |x| is below 2^limit, by its square rounded at
/// 2^23 (so 1 or 2 short of 2^20 or 2^21 counts as there); returns the halvings.
fn headroom(x: []Word, limit: u5) i32 {
    const mx = fx.maxAbs(x);
    const sq = fx.pshr(mx * mx, 23);
    var s: u6 = 0;
    while ((sq >> (2 * s)) >= (@as(Acc, 1) << (2 * @as(u6, limit) - 23))) s += 1;
    if (s == 0) return 0;
    for (x) |*v| v.* = fx.w(fx.pshr(v.*, s));
    return s;
}

fn bfly2(f: []Word, n: usize) void {
    const tw: Word = q23(0.7071067812);
    for (0..n) |i| {
        const o = f[i * 16 ..];
        const a0 = ld(o, 4);
        st(o, 4, csub(ld(o, 0), a0));
        st(o, 0, cadd(ld(o, 0), a0));
        const b1 = ld(o, 5);
        const a1: Cx = .{ .r = smul(b1.r + b1.i, tw), .i = smul(b1.i - b1.r, tw) };
        st(o, 5, csub(ld(o, 1), a1));
        st(o, 1, cadd(ld(o, 1), a1));
        const b2 = ld(o, 6);
        const a2: Cx = .{ .r = b2.i, .i = -b2.r };
        st(o, 6, csub(ld(o, 2), a2));
        st(o, 2, cadd(ld(o, 2), a2));
        const b3 = ld(o, 7);
        const a3: Cx = .{ .r = smul(b3.i - b3.r, tw), .i = smul(-(b3.i + b3.r), tw) };
        st(o, 7, csub(ld(o, 3), a3));
        st(o, 3, cadd(ld(o, 3), a3));
    }
}

fn bfly4(f: []Word, fstride: usize, m: usize, n: usize, mm: usize) void {
    for (0..n) |i| {
        const o = f[2 * i * mm ..];
        for (0..m) |j| {
            const s0 = if (m == 1) ld(o, j + m) else cmul(ld(o, j + m), twiddles[j * fstride]);
            const s1 = if (m == 1) ld(o, j + 2 * m) else cmul(ld(o, j + 2 * m), twiddles[2 * j * fstride]);
            const s2 = if (m == 1) ld(o, j + 3 * m) else cmul(ld(o, j + 3 * m), twiddles[3 * j * fstride]);
            const s5 = csub(ld(o, j), s1);
            const f0 = cadd(ld(o, j), s1);
            const s3 = cadd(s0, s2);
            const s4 = csub(s0, s2);
            st(o, j + 2 * m, csub(f0, s3));
            st(o, j, cadd(f0, s3));
            st(o, j + m, .{ .r = s5.r + s4.i, .i = s5.i - s4.r });
            st(o, j + 3 * m, .{ .r = s5.r - s4.i, .i = s5.i + s4.r });
        }
    }
}

fn bfly3(f: []Word, fstride: usize, m: usize, n: usize, mm: usize) void {
    const epi3: Word = q23(-0.86602540378);
    for (0..n) |i| {
        const o = f[2 * i * mm ..];
        for (0..m) |k| {
            const s1 = cmul(ld(o, k + m), twiddles[k * fstride]);
            const s2 = cmul(ld(o, k + 2 * m), twiddles[2 * k * fstride]);
            const s3 = cadd(s1, s2);
            var s0 = csub(s1, s2);
            var fm: Cx = .{ .r = ld(o, k).r - (s3.r >> 1), .i = ld(o, k).i - (s3.i >> 1) };
            s0 = .{ .r = smul(s0.r, epi3), .i = smul(s0.i, epi3) };
            st(o, k, cadd(ld(o, k), s3));
            st(o, k + 2 * m, .{ .r = fm.r + s0.i, .i = fm.i - s0.r });
            fm = .{ .r = fm.r - s0.i, .i = fm.i + s0.r };
            st(o, k + m, fm);
        }
    }
}

fn bfly5(f: []Word, fstride: usize, m: usize, n: usize, mm: usize) void {
    const ya: Cx = .{ .r = q23(0.30901699437), .i = q23(-0.95105651630) };
    const yb: Cx = .{ .r = q23(-0.80901699437), .i = q23(-0.58778525229) };
    for (0..n) |i| {
        const o = f[2 * i * mm ..];
        for (0..m) |u| {
            const s0 = ld(o, u);
            const s1 = cmul(ld(o, u + m), twiddles[u * fstride]);
            const s2 = cmul(ld(o, u + 2 * m), twiddles[2 * u * fstride]);
            const s3 = cmul(ld(o, u + 3 * m), twiddles[3 * u * fstride]);
            const s4 = cmul(ld(o, u + 4 * m), twiddles[4 * u * fstride]);
            const s7 = cadd(s1, s4);
            const s10 = csub(s1, s4);
            const s8 = cadd(s2, s3);
            const s9 = csub(s2, s3);
            st(o, u, .{ .r = s0.r + (s7.r + s8.r), .i = s0.i + (s7.i + s8.i) });
            const s5: Cx = .{ .r = s0.r + dot(s7.r, ya.r, s8.r, yb.r), .i = s0.i + dot(s7.i, ya.r, s8.i, yb.r) };
            const s6: Cx = .{ .r = dot(s10.i, ya.i, s9.i, yb.i), .i = -dot(s10.r, ya.i, s9.r, yb.i) };
            st(o, u + m, csub(s5, s6));
            st(o, u + 4 * m, cadd(s5, s6));
            const s11: Cx = .{ .r = s0.r + dot(s7.r, yb.r, s8.r, ya.r), .i = s0.i + dot(s7.i, yb.r, s8.i, ya.r) };
            const s12: Cx = .{ .r = dot(s9.i, ya.i, -s10.i, yb.i), .i = dot(s10.r, yb.i, -s9.r, ya.i) };
            st(o, u + 2 * m, cadd(s11, s12));
            st(o, u + 3 * m, csub(s11, s12));
        }
    }
}

/// opus_fft_impl on bit-reversed input, with a headroom check before each stage. Returns the
/// halvings applied.
fn fft(f: []Word, shift: usize) i32 {
    const factors = factor_sets[shift];
    const stages = factors.len / 2;
    var fstride: [8]usize = undefined;
    fstride[0] = 1;
    for (0..stages) |l| fstride[l + 1] = fstride[l] * factors[2 * l];
    var e: i32 = 0;
    var i: usize = stages;
    while (i > 0) {
        i -= 1;
        const mm: usize = if (i != 0) factors[2 * i - 1] else 1;
        const p = factors[2 * i];
        const m = factors[2 * i + 1];
        e += headroom(f, if (p == 2) 21 else 20);
        const tws = fstride[i] << @intCast(shift);
        switch (p) {
            2 => bfly2(f, fstride[i]),
            3 => bfly3(f, tws, m, fstride[i], mm),
            4 => bfly4(f, tws, m, fstride[i], mm),
            5 => bfly5(f, tws, m, fstride[i], mm),
            else => unreachable,
        }
    }
    return e;
}

/// v * 2^s, rounded and saturated to a word.
fn toSig(v: Word, s: i32) Word {
    if (s >= 0) return fx.sat(@as(Acc, v) << @intCast(@min(s, 24)));
    return fx.w(fx.pshr(v, @intCast(@min(-s, 40))));
}

/// One inverse MDCT of size n = 1920 >> shift. `in` holds n/2 coefficients at `stride`, as
/// block mantissas with value in[k] * 2^e (Q12 signal units). `out` is the frame buffer at this
/// block: out[0, overlap/2) already holds the previous block's tail, which is overlap-added.
pub fn backward(in: []const Word, e_in: i32, stride: usize, out: []Word, shift: usize) void {
    const n = @as(usize, 1920) >> @intCast(shift);
    const n2 = n >> 1;
    const n4 = n >> 2;
    const tr = trig[shift];
    const ov = t.overlap;
    // bring the input to [2^20, 2^21)
    var mx: Acc = 0;
    for (0..n2) |k| mx = @max(mx, fx.abs(in[k * stride]));
    var e = e_in;
    var up: i32 = 0;
    if (mx != 0) up = 20 - fx.ilog2(mx);
    e -= up;
    const fbuf: []Word = out[ov / 2 ..][0..n2];
    // pre-rotation, stored in bit-reversed order (real and imaginary swapped: an FFT in place of
    // an IFFT)
    const br = bitrev[shift];
    for (0..n4) |i| {
        const x1: Word = fx.w(fx.shr(in[2 * i * stride], -up));
        const x2: Word = fx.w(fx.shr(in[(n2 - 1 - 2 * i) * stride], -up));
        const yr = dot(x2, tr[i], x1, tr[n4 + i]);
        const yi = dot(x1, tr[i], -x2, tr[n4 + i]);
        st(fbuf, br[i], .{ .r = yi, .i = yr });
    }
    e += fft(fbuf, shift);
    e += headroom(fbuf, 22);
    // post-rotation from both ends, in place
    const y: []Word = out[ov / 2 ..][0..n2];
    var i: usize = 0;
    while (i < (n4 + 1) >> 1) : (i += 1) {
        const p0 = 2 * i;
        const p1 = n2 - 2 - 2 * i;
        var re = y[p0 + 1];
        var im = y[p0];
        var t0 = tr[i];
        var t1 = tr[n4 + i];
        var yr = dot(re, t0, im, t1);
        var yi = dot(re, t1, -im, t0);
        re = y[p1 + 1];
        im = y[p1];
        y[p0] = yr;
        y[p1 + 1] = yi;
        t0 = tr[n4 - i - 1];
        t1 = tr[n2 - i - 1];
        yr = dot(re, t0, im, t1);
        yi = dot(re, t1, -im, t0);
        y[p1] = yr;
        y[p0 + 1] = yi;
    }
    // to signal words: value * 2^e in Q12 units is value * 2^(e - 6) in Q6
    const s = e - (12 - sig_shift);
    for (y) |*v| v.* = toSig(v.*, s);
    // the window's TDAC mirror
    for (0..ov / 2) |k| {
        const x1 = out[ov - 1 - k];
        const x2 = out[k];
        const w1 = window[k];
        const w2 = window[ov - 1 - k];
        out[k] = fx.sat(fx.pshr(fx.mul(w2, x2) - fx.mul(w1, x1), 23));
        out[ov - 1 - k] = fx.sat(fx.pshr(fx.mul(w1, x2) + fx.mul(w2, x1), 23));
    }
}

const testing = std.testing;

test "the window is power complementary" {
    for (0..t.overlap) |i| {
        const a: f64 = @floatFromInt(window[i]);
        const b: f64 = @floatFromInt(window[t.overlap - 1 - i]);
        try testing.expectApproxEqAbs(@as(f64, 1), (a * a + b * b) / (8388608.0 * 8388608.0), 1e-6);
    }
}

test "bit reversal tables are permutations" {
    for (bitrev) |br| {
        var seen: [480]bool = @splat(false);
        for (br) |v| {
            try testing.expect(!seen[v]);
            seen[v] = true;
        }
    }
}

test "fft matches a direct DFT at every size" {
    var prng = std.Random.DefaultPrng.init(1);
    const rnd = prng.random();
    var bad: usize = 0;
    for (0..4) |shift| {
        const nfft = @as(usize, 480) >> @intCast(shift);
        var x: [960]f64 = undefined;
        var f: [960]Word = undefined;
        for (0..nfft) |k| {
            const re = rnd.intRangeAtMost(i32, -(1 << 19), 1 << 19);
            const im = rnd.intRangeAtMost(i32, -(1 << 19), 1 << 19);
            x[2 * k] = @floatFromInt(re);
            x[2 * k + 1] = @floatFromInt(im);
            const b = bitrev[shift][k];
            f[2 * b] = fx.w(re);
            f[2 * b + 1] = fx.w(im);
        }
        const e = fft(f[0 .. 2 * nfft], shift);
        const scale = std.math.ldexp(@as(f64, 1), e);
        var err: f64 = 0;
        var pow: f64 = 0;
        for (0..nfft) |k| {
            var re: f64 = 0;
            var im: f64 = 0;
            for (0..nfft) |j| {
                const a = -2 * std.math.pi * @as(f64, @floatFromInt(j * k % nfft)) / @as(f64, @floatFromInt(nfft));
                re += x[2 * j] * @cos(a) - x[2 * j + 1] * @sin(a);
                im += x[2 * j] * @sin(a) + x[2 * j + 1] * @cos(a);
            }
            const dr = re - @as(f64, @floatFromInt(f[2 * k])) * scale;
            const di = im - @as(f64, @floatFromInt(f[2 * k + 1])) * scale;
            err += dr * dr + di * di;
            pow += re * re + im * im;
        }
        if (pow / err < 1e6) {
            std.debug.print("fft {d}: snr {d:.1} dB\n", .{ nfft, 10 * std.math.log10(pow / err) });
            bad += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}
