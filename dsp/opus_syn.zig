//! The CELT synthesis's data on sm1 (dsp/lib/opus_syn.sm, opus_mdct.sm): the IMDCT's tables,
//! computed as ref/opus/celt/mdct.zig computes its own (RFC 6716 4.3.7; libopus celt/mdct.c,
//! kiss_fft.c), the descriptors its loops read, the comb filter's tables (celt/celt.c), and
//! the state the synthesis keeps across frames, staged from the oracle's decoder.
const std = @import("std");
const opus = @import("opus");
const h = @import("harness.zig");
const map = @import("map.zig");

const t = opus.celt.tables;
const mdct = opus.celt.mdct;
const Word = opus.fx.Word;
const Celt = opus.celt.decoder.Decoder;

fn q23(x: f64) Word {
    const v = @round(x * 8388608.0);
    return @intFromFloat(std.math.clamp(v, -8388607.0, 8388607.0));
}

/// cos(2 pi (i + 1/8) / n), i < n / 2, Q23 (mdct.zig trigTable).
fn trig(comptime n: usize) [n / 2]Word {
    @setEvalBranchQuota(1000000);
    var tr: [n / 2]Word = undefined;
    for (0..n / 2) |i| tr[i] = q23(@cos(2.0 * std.math.pi * (@as(f64, @floatFromInt(i)) + 0.125) / @as(f64, @floatFromInt(n))));
    return tr;
}

/// exp(-2 pi i k / 480), Q23, re then im (mdct.zig twiddles).
fn twiddles() [960]Word {
    @setEvalBranchQuota(100000);
    var tw: [960]Word = undefined;
    for (0..480) |k| {
        const ph = -2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / 480.0;
        tw[2 * k] = q23(@cos(ph));
        tw[2 * k + 1] = q23(@sin(ph));
    }
    return tw;
}

/// Each FFT's factors (radix, remaining length) by libopus's shift, as mdct.zig lists them.
const factor_sets = [4][]const u16{
    &.{ 5, 96, 3, 32, 4, 8, 2, 4, 4, 1 },
    &.{ 5, 48, 3, 16, 4, 4, 4, 1 },
    &.{ 5, 24, 3, 8, 2, 4, 4, 1 },
    &.{ 5, 12, 3, 4, 4, 1 },
};

fn bitrevFill(f: []u16, at: usize, fout_in: usize, fstride: usize, factors: []const u16) void {
    const p = factors[0];
    const mm = factors[1];
    var fout = fout_in;
    var pos = at;
    for (0..p) |j| {
        if (mm == 1) {
            f[pos] = @intCast(fout + j);
        } else {
            bitrevFill(f, pos, fout, fstride * p, factors[2..]);
            fout += mm;
        }
        pos += fstride;
    }
}

/// The transforms a mono frame runs, by 2 LM + transient: the long one of 2N = 240 << LM
/// (libopus's shift 3 - LM), or M = 1 << LM short ones of 240 (shift 3) interleaved by M.
pub const Size = struct { shift: usize, stride: usize, blocks: usize };

fn size(lm: usize, transient: bool) Size {
    const m = @as(usize, 1) << @intCast(lm);
    return if (transient) .{ .shift = 3, .stride = m, .blocks = m } else .{ .shift = 3 - lm, .stride = 1, .blocks = 1 };
}

fn put(st: *h.emu.State, gpa: std.mem.Allocator, comptime name: []const u8, k: usize, v: i32) !void {
    try h.putY(st, gpa, map.at(name) + @as(u32, @intCast(k)), v);
}

fn putx(st: *h.emu.State, gpa: std.mem.Allocator, comptime name: []const u8, k: usize, v: i32) !void {
    try h.putX(st, gpa, map.at(name) + @as(u32, @intCast(k)), @intCast(v));
}

/// Everything the synthesis reads that no frame writes: X tables and constants, Y tables and
/// descriptors (opus_syn.sm's map).
pub fn stage(st: *h.emu.State, gpa: std.mem.Allocator) !void {
    const fb: i32 = @intCast(map.at("FB"));
    const dm: i32 = @intCast(map.at("DM"));
    const xs: i32 = @intCast(map.at("XS"));
    // the state as libopus's decoder starts it: decode_mem, the de-emphasis memory and the
    // post-filter's parameters all 0
    for (0..map.at("DM_LEN")) |k| try putx(st, gpa, "DM", k, 0);
    try putx(st, gpa, "SX_DEM", 0, 0);
    for (0..9) |k| try put(st, gpa, "PF", k, 0);
    try put(st, gpa, "SV_CLC", 0, 0);
    // de-emphasis stores into the slot unless told to add; the channel is channel 0
    for (channel(0), 0..) |v, k| try put(st, gpa, "SV_OUT", k, v);
    try h.putAllX(st, gpa, map.at("TRIG1920"), &trig(1920));
    try h.putAllX(st, gpa, map.at("TRIG960"), &trig(960));
    try h.putAllX(st, gpa, map.at("TRIG480"), &trig(480));
    try h.putAllX(st, gpa, map.at("TRIG240"), &trig(240));
    try h.putAllX(st, gpa, map.at("WINDOW"), &mdct.window);
    try h.putAllX(st, gpa, map.at("TWID"), &twiddles());
    // the comb's cross-fade weight f = window^2 >> 31 (Q15), times 2^8 (postfilter.zig comb)
    for (0..t.overlap) |i| {
        const w: i64 = mdct.window[i];
        try putx(st, gpa, "XF", i, @intCast((w * w) >> 31 << 8));
    }
    // radix-3 and radix-5 constants (mdct.zig bfly3, bfly5)
    const ks = [_]Word{ q23(0.30901699437), q23(-0.80901699437), q23(-0.95105651630), q23(-0.58778525229), -q23(-0.58778525229), -q23(-0.95105651630), q23(-0.86602540378) };
    for (ks, 0..) |v, k| try putx(st, gpa, "SX_K", k, v);
    // SIG_SAT's S = 300000000 in Q6, 2^23 + S, 2 S (sig_s)
    // 2^23 + S and 2 S as their 24-bit patterns (Word is i24; the unsigned mins read them so)
    const sat: i32 = 4687500;
    for ([_]i32{ sat, (1 << 23) + sat, 2 * sat }, 0..) |v, k| try putx(st, gpa, "SX_SAT", k, @as(Word, @truncate(v)));
    for (0..3) |a| for (0..3) |b| try put(st, gpa, "YS_CG", 3 * a + b, t.comb_gains[a][b]);

    // per FFT (shift 0..3: 480 >> shift points): the first point of each group of five as an X
    // address, and the stages in the order the FFT runs them, then the post-rotation's headroom
    var br_k: usize = 0;
    var stage_at: usize = 0;
    for (factor_sets, 0..) |f, shift| {
        const nfft = @as(usize, 480) >> @intCast(shift);
        var br: [480]u16 = undefined;
        bitrevFill(br[0..nfft], 0, 0, 1, f);
        std.debug.assert(f[0] == 5);
        for (0..nfft / 5) |g| {
            for (0..5) |d| std.debug.assert(br[5 * g + d] == br[5 * g] + d * f[1]);
            try put(st, gpa, "YS_BR", br_k, fb + 2 * @as(i32, br[5 * g]));
            br_k += 1;
        }
        const stages = f.len / 2;
        var fstride: [8]usize = undefined;
        fstride[0] = 1;
        for (0..stages) |l| fstride[l + 1] = fstride[l] * f[2 * l];
        var i: usize = stages;
        while (i > 0) {
            i -= 1;
            const p: i32 = f[2 * i];
            const m: i32 = f[2 * i + 1];
            const n: i32 = @intCast(fstride[i]);
            const mm = p * m;
            const tws: i32 = @intCast(fstride[i] << @intCast(shift));
            const std_ = [_]i32{ p, if (p == 2) 2 else 3, n, m, mm, 2 * mm - 1, 2 * tws, 2 * m - 1, 2 * (p - 1) * m - 1, 2 * (mm - m), 2 * m, 2 * mm };
            std.debug.assert(std_.len <= map.at("STW"));
            for (std_, 0..) |v, k| try put(st, gpa, "YS_ST", stage_at * map.at("STW") + k, v);
            stage_at += 1;
        }
        try put(st, gpa, "YS_ST", stage_at * map.at("STW"), 0);
        try put(st, gpa, "YS_ST", stage_at * map.at("STW") + 1, 1);
        stage_at += 1;
    }
    std.debug.assert(br_k == map.at("YS_BRL"));
    std.debug.assert(stage_at <= map.at("NST"));

    try records(st, gpa, "YS_SZI", "YS_REC", xs, dm);
}

/// A channel's synthesis scalars, Y:SV_OUT .. SV_SZI: channel 0 mono stores from the slot's
/// start; the music image's channels (lib/opus_music.sm) interleave, syn_ostep stepping first.
pub fn channel(ch: u1) [7]i32 {
    const dm: i32 = @intCast(if (ch == 0) map.at("DM") else map.at("DM2"));
    const out: i32 = @intCast(map.at("OUT"));
    return .{
        out,
        0,
        dm + 2048,
        dm,
        dm + @as(i32, @intCast(map.at("DM_LEN"))) + 2,
        @intCast(if (ch == 0) map.at("SX_DEM") else map.at("X2DEM")),
        @as(i32, @intCast(if (ch == 0) map.at("YS_SZI") else map.at("YS_SZI2"))) - 1,
    };
}

/// The music image's: channel 1's state (decode_mem, de-emphasis) as the decoder starts it, its
/// transforms' records (from X2S into DM2), and both channels' scalars at YM_CHT, the slot
/// interleaved (Y:SV_OUT one below the channel's first sample).
pub fn stageMusic(st: *h.emu.State, gpa: std.mem.Allocator) !void {
    const l2f = [24]i32{ 0, 8, 13, 16, 19, 21, 23, 24, 26, 27, 28, 29, 30, 31, 32, 32, 33, 34, 34, 35, 36, 36, 37, 37 };
    for (l2f, 0..) |v, k| try put(st, gpa, "YM_L2F", k, v); // rate.zig log2_frac_table
    // compute_theta's stereo flags (lib/opus_music.sm), clear outside a stereo band's theta
    inline for (.{ "YB_STH", "YB_TH2", "YB_STEP" }) |name| try put(st, gpa, name, 0, 0);
    for (0..map.at("DM_LEN") + 2) |k| try putx(st, gpa, "DM2", k, 0); // + xcp's two reads past it
    try putx(st, gpa, "X2DEM", 0, 0);
    // the transforms read a word past the coefficients' N, and a mono frame's copy into X2S
    // (opus_music.sm mm_celt, mem.sm xcp) two
    for ([_]usize{ 120, 240, 480, 960 }) |n| for (n..n + 2) |k| {
        try putx(st, gpa, "X2S", k, 0);
        if (n < 960) try putx(st, gpa, "XS", k, 0);
    };
    try records(st, gpa, "YS_SZI2", "YS_REC2", @intCast(map.at("X2S")), @intCast(map.at("DM2")));
    for (0..2) |c| {
        var v = channel(@intCast(c));
        v[0] += @as(i32, @intCast(c)) - 1;
        for (v, 0..) |w, k| try put(st, gpa, "YM_CHT", 7 * c + k, w);
    }
}

/// Per 2 LM + transient: the record (the transform's descriptor, then each block's, from X:xs
/// into decode_mem at X:dm), its address - 1 at `szi`.
fn records(st: *h.emu.State, gpa: std.mem.Allocator, comptime szi: []const u8, comptime recs: []const u8, xs: i32, dm: i32) !void {
    const fb: i32 = @intCast(map.at("FB"));
    var br_at: [4]usize = undefined;
    var st_at: [4]usize = undefined;
    var br_k: usize = 0;
    var stage_at: usize = 0;
    for (factor_sets, 0..) |f, shift| {
        const nfft = @as(usize, 480) >> @intCast(shift);
        br_at[shift] = br_k;
        br_k += nfft / 5;
        st_at[shift] = stage_at;
        stage_at += f.len / 2 + 1;
    }
    const trigs = [4]u32{ map.at("TRIG1920"), map.at("TRIG960"), map.at("TRIG480"), map.at("TRIG240") };
    var rec: usize = 0;
    for (0..4) |lm| for ([2]bool{ false, true }) |tr| {
        if (lm == 0 and tr) continue;
        const sz = size(lm, tr);
        const n_mdct = @as(usize, 1920) >> @intCast(sz.shift);
        const n2 = n_mdct / 2;
        const n4 = n_mdct / 4;
        const frame: i32 = @as(i32, 120) << @intCast(lm);
        try put(st, gpa, szi, 2 * lm + @intFromBool(tr), @as(i32, @intCast(map.at(recs) + rec)) - 1);
        const trig_at: i32 = @intCast(trigs[sz.shift]);
        const szd = [_]i32{
            @intCast(sz.stride),                                                       @intCast(2 * sz.stride),
            @intCast(n4),                                                              trig_at,
            trig_at + @as(i32, @intCast(n4)),                                          @as(i32, @intCast(map.at("YS_BR") + br_at[sz.shift])) - 1,
            @as(i32, @intCast(map.at("YS_ST") + st_at[sz.shift] * map.at("STW"))) - 1, fb + 2 * @as(i32, @intCast(n4)),
            @intCast(sz.blocks),                                                       2 * @as(i32, @intCast(n4 / 5)) - 1,
        };
        comptime std.debug.assert(szd.len == map.at("SZW"));
        for (szd, 0..) |v, k| try put(st, gpa, recs, rec + k, v);
        rec += szd.len;
        for (0..sz.blocks) |b| {
            const in: i32 = xs + @as(i32, @intCast(b));
            const out: i32 = dm + 2048 - frame + @as(i32, @intCast(120 * b));
            const str: i32 = @intCast(sz.stride);
            const bkd = [_]i32{ in, in + @as(i32, @intCast(n2)) * str, in + (@as(i32, @intCast(n2)) - 1) * str, out + 60, out + 60 + @as(i32, @intCast(n2)) - 1, out, out + 119 };
            for (bkd, 0..) |v, k| try put(st, gpa, recs, rec + k, v);
            for (bkd.len..map.at("BKW")) |k| try put(st, gpa, recs, rec + k, 0); // ycpy reads BKW
            rec += map.at("BKW");
        }
    };
    std.debug.assert(rec <= map.at("YS_ST") - map.at("YS_REC"));
}

/// The synthesis's state across frames from the oracle's decoder `c`: decode_mem, the
/// post-filter's old and current parameters, the de-emphasis memory.
pub fn stageState(st: *h.emu.State, gpa: std.mem.Allocator, c: *const Celt) !void {
    for (c.decode_mem[0], 0..) |v, k| try putx(st, gpa, "DM", k, v);
    const pf = [_]i32{ c.postfilter_period_old, c.postfilter_gain_old, @intCast(c.postfilter_tapset_old), c.postfilter_period, c.postfilter_gain, @intCast(c.postfilter_tapset) };
    for (pf, 0..) |v, k| try put(st, gpa, "PF", k, v);
    try putx(st, gpa, "SX_DEM", 0, c.preemph_mem[0]);
}

/// The frame's input: the denormalised coefficients X:XS, their exponent Y:SV_E, and the flags
/// and post-filter parameters celt_front left in Y.
pub fn stageFrame(st: *h.emu.State, gpa: std.mem.Allocator, freq: []const Word, e: i32, transient: bool, pf_pitch: i32, pf_gain: i32, pf_tapset: usize, lm: u2) !void {
    try put(st, gpa, "CL_LM", 0, lm);
    for (freq, 0..) |v, k| try putx(st, gpa, "XS", k, v);
    try put(st, gpa, "SV_E", 0, e);
    try put(st, gpa, "CL_TRANS", 0, @intFromBool(transient));
    try put(st, gpa, "CL_PFP", 0, pf_pitch);
    try put(st, gpa, "CL_PFG", 0, pf_gain);
    try put(st, gpa, "CL_PFT", 0, @intCast(pf_tapset));
}
