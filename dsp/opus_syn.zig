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

const factor_sets = [2][]const u16{
    &.{ 5, 96, 3, 32, 4, 8, 2, 4, 4, 1 },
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

/// The two transform sizes the 20 ms mono frame runs: 1920 (one long block) and 240 (eight
/// short ones), libopus's shift 0 and 3.
pub const Size = struct { n: usize, shift: usize, factors: []const u16, stride: usize, blocks: usize };
pub const sizes = [2]Size{
    .{ .n = 1920, .shift = 0, .factors = factor_sets[0], .stride = 1, .blocks = 1 },
    .{ .n = 240, .shift = 3, .factors = factor_sets[1], .stride = 8, .blocks = 8 },
};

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
    // de-emphasis stores into the slot unless told to add
    try put(st, gpa, "SV_OUT", 0, @intCast(map.at("OUT")));
    try put(st, gpa, "SV_ACC", 0, 0);
    try h.putAllX(st, gpa, map.at("TRIG1920"), &trig(1920));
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
    for (0..3) |a| for (0..3) |b| try put(st, gpa, "YS_CG", 3 * a + b, t.comb_gains[a][b]);

    const fbe = [2]i32{ fb + 960, fb + 120 };
    var stage_at: usize = 0;
    inline for (sizes, 0..) |sz, si| {
        const nfft = @as(usize, 480) >> @intCast(sz.shift);
        const n2 = sz.n / 2;
        const n4 = sz.n / 4;
        // bit reversal as the X addresses of the FFT's input points
        var br: [480]u16 = undefined;
        bitrevFill(br[0..nfft], 0, 0, 1, sz.factors);
        const br_name = if (si == 0) "YS_BR0" else "YS_BR3";
        for (0..nfft) |i| try put(st, gpa, br_name, i, fb + 2 * @as(i32, br[i]));
        // the size's descriptor
        const trig_at: i32 = @intCast(if (si == 0) map.at("TRIG1920") else map.at("TRIG240"));
        const szd = [_]i32{
            @intCast(sz.stride), @intCast(2 * sz.stride), @intCast(n4), trig_at, trig_at + @as(i32, @intCast(n4)),
            @as(i32, @intCast(map.at(br_name))) - 1, @as(i32, @intCast(map.at("YS_ST") + stage_at * map.at("STW"))) - 1, fbe[si],
            @intCast(sz.blocks),
        };
        std.debug.assert(szd.len <= map.at("SZW"));
        for (szd, 0..) |v, k| try put(st, gpa, "YS_SZ", si * map.at("SZW") + k, v);
        // the stages, in the order the FFT runs them, then the post-rotation's headroom
        const f = sz.factors;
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
            const tws: i32 = @intCast(fstride[i] << @intCast(sz.shift));
            const std_ = [_]i32{ p, if (p == 2) 2 else 3, n, m, mm, 2 * mm - 1, 2 * tws, 2 * m - 1, 2 * (p - 1) * m - 1, 2 * (mm - m), 2 * m, 2 * mm };
            std.debug.assert(std_.len <= map.at("STW"));
            for (std_, 0..) |v, k| try put(st, gpa, "YS_ST", stage_at * map.at("STW") + k, v);
            stage_at += 1;
        }
        try put(st, gpa, "YS_ST", stage_at * map.at("STW"), 0);
        try put(st, gpa, "YS_ST", stage_at * map.at("STW") + 1, 1);
        stage_at += 1;
        // the blocks
        for (0..sz.blocks) |b| {
            const in: i32 = xs + @as(i32, @intCast(b));
            const out: i32 = dm + 2048 - 960 + @as(i32, @intCast(120 * b));
            const str: i32 = @intCast(sz.stride);
            const bkd = [_]i32{ in, in + @as(i32, @intCast(n2)) * str, in + (@as(i32, @intCast(n2)) - 1) * str, out + 60, out + 60 + @as(i32, @intCast(n2)) - 1, out, out + 119 };
            const at = (if (si == 0) 0 else 1 + b) * map.at("BKW");
            for (bkd, 0..) |v, k| try put(st, gpa, "YS_BK", at + k, v);
        }
    }
    std.debug.assert(stage_at <= map.at("NST"));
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
pub fn stageFrame(st: *h.emu.State, gpa: std.mem.Allocator, freq: []const Word, e: i32, transient: bool, pf_pitch: i32, pf_gain: i32, pf_tapset: usize) !void {
    for (freq, 0..) |v, k| try putx(st, gpa, "XS", k, v);
    try put(st, gpa, "SV_E", 0, e);
    try put(st, gpa, "CL_TRANS", 0, @intFromBool(transient));
    try put(st, gpa, "CL_PFP", 0, pf_pitch);
    try put(st, gpa, "CL_PFG", 0, pf_gain);
    try put(st, gpa, "CL_PFT", 0, @intCast(pf_tapset));
}
