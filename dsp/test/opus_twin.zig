//! The oracle's mono CELT frame (ref/opus/celt/decoder.zig `decode`; RFC 6716 4.3) restated
//! stage by stage, with a snapshot after each, for the sm1 stage tests: a stage's test stages
//! the snapshot before it into sm1 memory (opus_map.sm's layout, `stageRange`, `stageCelt`)
//! and compares sm1's result with the snapshot after it. `frames` gives modes.pkts's
//! mono CELT-only 20 ms frames, each with the oracle's CELT state just before it; the test
//! below checks the restatement against the oracle's own `decode`, word for word.
const std = @import("std");
const opus = @import("opus");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const pk = @import("opus_pkts.zig");
const report = @import("stats.zig").report;

pub const range = opus.range;
pub const fx = opus.fx;
pub const t = opus.celt.tables;
pub const rate = opus.celt.rate;
pub const energy = opus.celt.energy;
pub const bands = opus.celt.bands;
pub const vq = opus.celt.vq;
pub const mdct = opus.celt.mdct;
pub const postfilter = opus.celt.postfilter;
pub const Celt = opus.celt.decoder.Decoder;
const Word = fx.Word;
const nb = t.nb_ebands;
const bitres = range.bitres;
pub const mem_len = opus.celt.decoder.decode_buffer_size + t.overlap;

/// One frame's stages. `rd_*` is the range decoder after the stage; arrays are per band.
pub const Snap = struct {
    // the opening (celt_front): flags and coarse energies
    silence: bool = false,
    pf_pitch: i32 = 0,
    pf_gain: Word = 0,
    pf_tapset: usize = 0,
    transient: bool = false,
    intra: bool = false,
    old_coarse: energy.Bands = undefined,
    rd_coarse: range.Decoder = undefined,
    // tf_decode, spread, the caps, dynalloc, the trim, the anti-collapse reserve
    tf_res: [nb]i32 = @splat(0),
    spread: u32 = 0,
    cap: [nb]i32 = undefined,
    offsets: [nb]i32 = @splat(0),
    alloc_trim: i32 = 0,
    /// clt_compute_allocation's `total`: the bits left in 1/8 bits, less the reserve
    alloc_bits: i32 = 0,
    anti_collapse_rsv: i32 = 0,
    rd_trim: range.Decoder = undefined,
    // the allocation, then the fine energies
    alloc: rate.Allocation = .{},
    rd_alloc: range.Decoder = undefined,
    old_fine: energy.Bands = undefined,
    rd_fine: range.Decoder = undefined,
    // the shapes (quant_all_bands): X, the collapse masks, the folding seed after
    x: [960]Word = @splat(0),
    collapse_masks: [nb]u8 = @splat(0),
    seed: u32 = 0,
    rd_bands: range.Decoder = undefined,
    // anti-collapse's bit, the final energies, X after anti-collapse
    anti_collapse_on: bool = false,
    old_final: energy.Bands = undefined,
    rd_final: range.Decoder = undefined,
    x_ac: [960]Word = undefined,
    /// the energies anti-collapse and denormalise read (after the silence reset)
    old_synth: energy.Bands = undefined,
    // denormalise: the coefficients and their block exponent
    freq: [960]Word = undefined,
    freq_e: i32 = 0,
    /// decode_mem after the shift by n (before the IMDCT), after the IMDCT and SIG_SAT, after
    /// the post-filter
    mem_shifted: [mem_len]Word = undefined,
    mem_imdct: [mem_len]Word = undefined,
    mem_comb: [mem_len]Word = undefined,
    pcm: [960]i16 = undefined,
    /// the decoder's state after the frame
    after: Celt = undefined,
};

fn tfDecode(start: usize, end: usize, transient: bool, tf_res: *[nb]i32, lm: u2, dec: *range.Decoder) void {
    var budget: u32 = dec.storage * 8;
    var tell: u32 = @intCast(dec.tell());
    var logp: u5 = if (transient) 2 else 4;
    const tf_select_rsv = lm > 0 and tell + logp + 1 <= budget;
    budget -= @intFromBool(tf_select_rsv);
    var tf_changed: i32 = 0;
    var curr: i32 = 0;
    for (start..end) |i| {
        if (tell + logp <= budget) {
            curr ^= @intFromBool(dec.bitLogp(logp));
            tell = @intCast(dec.tell());
            tf_changed |= curr;
        }
        tf_res[i] = curr;
        logp = if (transient) 4 else 5;
    }
    var tf_select: usize = 0;
    const base: usize = 4 * @as(usize, @intFromBool(transient));
    const tc: usize = @intCast(tf_changed);
    if (tf_select_rsv and t.tf_select_table[lm][base + tc] != t.tf_select_table[lm][base + 2 + tc]) {
        tf_select = @intFromBool(dec.bitLogp(1));
    }
    for (start..end) |i| tf_res[i] = t.tf_select_table[lm][base + 2 * tf_select + @as(usize, @intCast(tf_res[i]))];
}

/// The oracle's `decode` for one mono frame (one coded channel, one output channel, `pcm` not
/// accumulated), its stages snapshotted into `s`. `self` is updated as `decode` would.
pub fn frame(self: *Celt, dec: *range.Decoder, len: usize, n: usize, s: *Snap) void {
    std.debug.assert(self.channels == 1 and self.stream_channels == 1);
    var lm: u2 = 0;
    while ((@as(usize, t.short_mdct_size) << lm) != n) lm += 1;
    const start = self.start;
    const end = self.end;
    const eff_end = @min(end, nb);
    const old = &self.old_ebands;
    for (0..nb) |i| old[i] = @max(old[i], old[nb + i]);
    const total_bits0: i32 = @intCast(len * 8);
    var tell: i32 = dec.tell();
    var silence = false;
    if (tell >= total_bits0) {
        silence = true;
    } else if (tell == 1) silence = dec.bitLogp(15);
    if (silence) {
        tell = total_bits0;
        dec.nbits_total += tell - dec.tell();
    }
    var pf_gain: Word = 0;
    var pf_pitch: i32 = 0;
    var pf_tapset: usize = 0;
    if (start == 0 and tell + 16 <= total_bits0) {
        if (dec.bitLogp(1)) {
            const octave: u5 = @intCast(dec.uint(6));
            pf_pitch = (@as(i32, 16) << octave) + @as(i32, @intCast(dec.bits(4 + octave))) - 1;
            const qg: i32 = @intCast(dec.bits(3));
            if (dec.tell() + 2 <= total_bits0) pf_tapset = dec.icdf(&t.tapset_icdf, 2);
            pf_gain = fx.w(3072 * (qg + 1));
        }
        tell = dec.tell();
    }
    var transient = false;
    if (lm > 0 and tell + 3 <= total_bits0) {
        transient = dec.bitLogp(3);
        tell = dec.tell();
    }
    const intra = if (tell + 3 <= total_bits0) dec.bitLogp(3) else false;
    energy.unquantCoarse(start, end, old, intra, dec, 1, lm);
    s.silence = silence;
    s.pf_pitch = pf_pitch;
    s.pf_gain = pf_gain;
    s.pf_tapset = pf_tapset;
    s.transient = transient;
    s.intra = intra;
    s.old_coarse = old.*;
    s.rd_coarse = dec.*;

    tfDecode(start, end, transient, &s.tf_res, lm, dec);
    tell = dec.tell();
    var spread: u32 = vq.spread_normal;
    if (tell + 4 <= total_bits0) spread = dec.icdf(&t.spread_icdf, 5);
    s.spread = spread;
    rate.initCaps(&s.cap, lm, 1);
    var dynalloc_logp: u5 = 6;
    var total_bits: i32 = total_bits0 << bitres;
    var tellf: i32 = @intCast(dec.tellFrac());
    for (start..end) |i| {
        const width: i32 = rate.width(i) << lm;
        const quanta: i32 = @min(width << bitres, @max(6 << bitres, width));
        var loop_logp = dynalloc_logp;
        var boost: i32 = 0;
        while (tellf + (@as(i32, loop_logp) << bitres) < total_bits and boost < s.cap[i]) {
            const flag = dec.bitLogp(loop_logp);
            tellf = @intCast(dec.tellFrac());
            if (!flag) break;
            boost += quanta;
            total_bits -= quanta;
            loop_logp = 1;
        }
        s.offsets[i] = boost;
        if (boost > 0) dynalloc_logp = @max(2, dynalloc_logp - 1);
    }
    s.alloc_trim = if (tellf + (6 << bitres) <= total_bits) @intCast(dec.icdf(&t.trim_icdf, 7)) else 5;
    var bits: i32 = (total_bits0 << bitres) - @as(i32, @intCast(dec.tellFrac())) - 1;
    s.anti_collapse_rsv = if (transient and lm >= 2 and bits >= (@as(i32, lm) + 2) << bitres) 1 << bitres else 0;
    bits -= s.anti_collapse_rsv;
    s.alloc_bits = bits;
    s.rd_trim = dec.*;

    s.alloc = rate.compute(start, end, &s.offsets, &s.cap, s.alloc_trim, bits, 1, lm, dec);
    s.rd_alloc = dec.*;
    energy.unquantFine(start, end, old, &s.alloc.fine_quant, dec, 1);
    s.old_fine = old.*;
    s.rd_fine = dec.*;

    const mem = &self.decode_mem[0];
    std.mem.copyForwards(Word, mem[0 .. mem_len - n], mem[n..mem_len]);
    s.mem_shifted = mem.*;
    var collapse_masks: [2 * nb]u8 = @splat(0);
    var x_buf: [2 * 960]Word = @splat(0);
    bands.quantAll(.{
        .start = start,
        .end = end,
        .x = x_buf[0..n],
        .y = null,
        .collapse_masks = collapse_masks[0..nb],
        .pulses = &s.alloc.pulses,
        .short_blocks = transient,
        .spread = spread,
        .dual_stereo = s.alloc.dual_stereo,
        .intensity = s.alloc.intensity,
        .tf_res = &s.tf_res,
        .total_bits = @as(i32, @intCast(len * (8 << bitres))) - s.anti_collapse_rsv,
        .balance = s.alloc.balance,
        .lm = lm,
        .coded_bands = s.alloc.coded_bands,
        .disable_inv = self.disable_inv,
    }, dec, &self.rng);
    @memcpy(s.x[0..n], x_buf[0..n]);
    @memcpy(&s.collapse_masks, collapse_masks[0..nb]);
    s.seed = self.rng;
    s.rd_bands = dec.*;

    var anti_collapse_on = false;
    if (s.anti_collapse_rsv > 0) anti_collapse_on = dec.bits(1) != 0;
    energy.unquantFinalise(start, end, old, &s.alloc.fine_quant, &s.alloc.fine_priority, @as(i32, @intCast(len * 8)) - dec.tell(), dec, 1);
    s.anti_collapse_on = anti_collapse_on;
    s.old_final = old.*;
    s.rd_final = dec.*;
    if (anti_collapse_on) bands.antiCollapse(&x_buf, &collapse_masks, lm, 1, n, start, end, old, &self.old_loge, &self.old_loge2, &s.alloc.pulses, self.rng);
    @memcpy(s.x_ac[0..n], x_buf[0..n]);
    if (silence) {
        for (old) |*e| e.* = -28 << 10;
    }
    s.old_synth = old.*;

    // synthesis (decoder.zig `synthesis`, cc = c = 1)
    const mm: usize = @as(usize, 1) << lm;
    const b: usize = if (transient) mm else 1;
    const nbk: usize = if (transient) t.short_mdct_size else @as(usize, t.short_mdct_size) << lm;
    const shift: usize = if (transient) t.max_lm else t.max_lm - lm;
    const at = opus.celt.decoder.decode_buffer_size - n;
    s.freq_e = bands.denormalise(x_buf[0..n], &s.freq, old, start, eff_end, mm, silence);
    for (0..b) |k| mdct.backward(s.freq[k..], s.freq_e, b, mem[at + nbk * k ..], shift);
    for (mem[at .. at + n]) |*v| v.* = fx.w(fx.satTo(v.*, mdct.sig_sat));
    s.mem_imdct = mem.*;

    self.postfilter_period = @max(self.postfilter_period, postfilter.min_period);
    self.postfilter_period_old = @max(self.postfilter_period_old, postfilter.min_period);
    postfilter.comb(mem, at, self.postfilter_period_old, self.postfilter_period, t.short_mdct_size, self.postfilter_gain_old, self.postfilter_gain, self.postfilter_tapset_old, self.postfilter_tapset, t.overlap);
    if (lm != 0) postfilter.comb(mem, at + t.short_mdct_size, self.postfilter_period, pf_pitch, n - t.short_mdct_size, self.postfilter_gain, pf_gain, self.postfilter_tapset, pf_tapset, t.overlap);
    s.mem_comb = mem.*;
    self.postfilter_period_old = self.postfilter_period;
    self.postfilter_gain_old = self.postfilter_gain;
    self.postfilter_tapset_old = self.postfilter_tapset;
    self.postfilter_period = pf_pitch;
    self.postfilter_gain = pf_gain;
    self.postfilter_tapset = pf_tapset;
    if (lm != 0) {
        self.postfilter_period_old = self.postfilter_period;
        self.postfilter_gain_old = self.postfilter_gain;
        self.postfilter_tapset_old = self.postfilter_tapset;
    }
    @memcpy(old[nb .. 2 * nb], old[0..nb]);
    if (!transient) {
        self.old_loge2 = self.old_loge;
        self.old_loge = old.*;
    } else {
        for (&self.old_loge, old) |*l, e| l.* = @min(l.*, e);
    }
    for (0..2) |ch| {
        for (0..start) |i| {
            old[ch * nb + i] = 0;
            self.old_loge[ch * nb + i] = -28 << 10;
            self.old_loge2[ch * nb + i] = -28 << 10;
        }
        for (end..nb) |i| {
            old[ch * nb + i] = 0;
            self.old_loge[ch * nb + i] = -28 << 10;
            self.old_loge2[ch * nb + i] = -28 << 10;
        }
    }
    self.rng = dec.rng;
    // de-emphasis (decoder.zig `deemphasis`, one channel, not accumulated)
    const coef: Word = fx.w(t.preemph);
    var m = self.preemph_mem[0];
    const xs = mem[opus.celt.decoder.decode_buffer_size - n .. opus.celt.decoder.decode_buffer_size];
    for (0..n) |j| {
        const tmp = fx.sat(@as(fx.Acc, xs[j]) + m);
        m = fx.w(fx.mulRnd(coef, tmp, 15));
        s.pcm[j] = fx.sat16(fx.pshr(tmp, mdct.sig_shift));
    }
    self.preemph_mem[0] = m;
    s.after = self.*;
}

/// One of the clip's frames: the packet (its TOC at byte 0, the frame from byte 1) and the
/// oracle's CELT state just before the frame (start, end set as the Opus layer sets them).
pub const Frame = struct { pkt: []const u8, before: Celt, n: usize = 960, lm: u2 = 3 };

/// The mono CELT-only one-frame packets of `pkts` (modes.pkts: 91 of 20 ms), each with the state
/// before it and its size, from a run of the whole oracle decoder (caller frees).
pub fn frames(gpa: std.mem.Allocator, pkts: []const []const u8) ![]Frame {
    var list: std.ArrayList(Frame) = .empty;
    errdefer list.deinit(gpa);
    const dec = try gpa.create(opus.decoder.Decoder);
    defer gpa.destroy(dec);
    dec.* = opus.decoder.Decoder.init(1);
    var pcm: [opus.decoder.max_frame * 2]i16 = undefined;
    for (pkts) |p| {
        const toc = opus.packet.Toc.parse(p[0]);
        if (toc.mode == .celt and p[0] & 3 == 0 and !toc.stereo) {
            var before = dec.celt;
            if (dec.prev_mode) |pm| if (pm != .celt and !dec.prev_redundancy) before.reset();
            before.start = 0;
            before.end = switch (toc.bandwidth) {
                .nb => 13,
                .mb, .wb => 17,
                .swb => 19,
                .fb => 21,
            };
            before.stream_channels = 1;
            const n: usize = toc.frame_size;
            const lm: u2 = switch (n) {
                120 => 0,
                240 => 1,
                480 => 2,
                else => 3,
            };
            try list.append(gpa, .{ .pkt = p, .before = before, .n = n, .lm = lm });
        }
        _ = try dec.decode(p, &pcm);
    }
    return list.toOwnedSlice(gpa);
}

/// The fixtures' CELT frames: modes.pkts (20 ms) and a clip per smaller frame size (LM 0, NB then
/// FB; LM 1; LM 2), each fixture decoded from its own start (caller frees).
pub fn allFrames(gpa: std.mem.Allocator) ![]Frame {
    var list: std.ArrayList(Frame) = .empty;
    errdefer list.deinit(gpa);
    inline for (.{ "modes.pkts", "celt_lm0.pkts", "celt_lm1.pkts", "celt_lm2.pkts" }) |file| {
        const pkts = try pk.split(gpa, @embedFile(file));
        defer gpa.free(pkts);
        const fs = try frames(gpa, pkts);
        defer gpa.free(fs);
        try list.appendSlice(gpa, fs);
    }
    return list.toOwnedSlice(gpa);
}

fn sw(v: anytype) u32 {
    return @as(u24, @bitCast(@as(i24, @intCast(v))));
}

/// The packet into Y:PKT (two bytes a word, big-endian) and the range decoder `d` into X:RS,
/// on the frame from byte `fb` of the packet (RS_K = 0: no chain pending).
pub fn stageRange(st: *h.emu.State, gpa: std.mem.Allocator, pkt: []const u8, fb: u32, d: range.Decoder) !void {
    var j: usize = 0;
    while (j < pkt.len) : (j += 2) {
        const lo: i32 = if (j + 1 < pkt.len) pkt[j + 1] else 0;
        try h.putY(st, gpa, map.at("PKT") + @as(u32, @intCast(j / 2)), @as(i32, pkt[j]) << 8 | lo);
    }
    // RS_RH .. RS_K, in opus_map.sm's order
    const x = [_]u32{
        d.rng >> 15, d.rng & 0x7FFF,    d.val >> 15,                  d.val & 0x7FFF,
        d.ext >> 15, d.ext & 0x7FFF,    d.rem,                        d.offs,
        d.storage,   sw(d.nbits_total), d.end_offs * 8 - d.nend_bits, fb,
        0,           0,
    };
    comptime std.debug.assert(map.at("RS_K") == map.at("RS_RH") + 13);
    for (x, 0..) |v, k| try h.putX(st, gpa, map.at("RS_RH") + @as(u32, @intCast(k)), @as(i24, @bitCast(@as(u24, @truncate(v)))));
}

/// Checks sm1's range decoder state at X:RS against `d` (rng, val, the cursors).
pub fn expectRange(st: *h.emu.State, d: range.Decoder) !void {
    const rng = (st.readX(map.at("RS_RH")).? << 15) + st.readX(map.at("RS_RL")).?;
    const val = (st.readX(map.at("RS_VH")).? << 15) + st.readX(map.at("RS_VL")).?;
    try std.testing.expectEqual(d.rng, rng);
    try std.testing.expectEqual(d.val, val);
    try std.testing.expectEqual(d.offs, st.readX(map.at("RS_OFFS")).?);
    try std.testing.expectEqual(sw(d.nbits_total), st.readX(map.at("RS_NBT")).?);
    try std.testing.expectEqual(d.end_offs * 8 - d.nend_bits, st.readX(map.at("RS_EBIT")).?);
}

/// The CELT state sm1 keeps across frames, as `c` holds it: the energies (X:EB_OLD, EB_LOGE,
/// EB_LOGE2). Later stages add theirs here (decode_mem, the post-filter, de-emphasis).
pub fn stageCelt(st: *h.emu.State, gpa: std.mem.Allocator, c: *const Celt) !void {
    for (0..2 * nb) |i| {
        const k: u32 = @intCast(i);
        try h.putX(st, gpa, map.at("EB_OLD") + k, c.old_ebands[i]);
        try h.putX(st, gpa, map.at("EB_LOGE") + k, c.old_loge[i]);
        try h.putX(st, gpa, map.at("EB_LOGE2") + k, c.old_loge2[i]);
    }
    try h.putX(st, gpa, map.at("XQ_SH"), @intCast(c.rng >> 16));
    try h.putX(st, gpa, map.at("XQ_SL"), @intCast(c.rng & 0xFFFF));
}

test "the twin restates the oracle's CELT frame" {
    const gpa = std.testing.allocator;
    const fs = try allFrames(gpa);
    defer gpa.free(fs);
    try std.testing.expect(fs.len > 50);
    const s = try gpa.create(Snap);
    defer gpa.destroy(s);
    const a = try gpa.create(Celt);
    defer gpa.destroy(a);
    const b = try gpa.create(Celt);
    defer gpa.destroy(b);
    var transients: [4]usize = @splat(0);
    var anti: [4]usize = @splat(0);
    var per: [4]usize = @splat(0);
    for (fs) |f| {
        a.* = f.before;
        b.* = f.before;
        var da = range.Decoder.init(f.pkt[1..]);
        var db = range.Decoder.init(f.pkt[1..]);
        s.* = .{};
        frame(a, &da, f.pkt.len - 1, f.n, s);
        var pcm: [960]i16 = undefined;
        b.decode(&db, f.pkt.len - 1, f.n, pcm[0..f.n], false);
        try std.testing.expectEqualSlices(i16, pcm[0..f.n], s.pcm[0..f.n]);
        try std.testing.expectEqual(db.rng, da.rng);
        try std.testing.expect(std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b)));
        per[f.lm] += 1;
        if (s.transient) transients[f.lm] += 1;
        if (s.anti_collapse_on) anti[f.lm] += 1;
    }
    report("opus twin: frames by LM {any}, transient {any}, anti-collapse {any}\n", .{ per, transients, anti });
}
