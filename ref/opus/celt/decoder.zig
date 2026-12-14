//! The CELT layer (RFC 6716 §4.3), after libopus celt/celt_decoder.c celt_decode_with_ec and
//! deemphasis: frame flags, energies, allocation, shapes, synthesis, the post-filter and the
//! de-emphasis to 16-bit PCM. No packet loss concealment: a missing frame is the caller's
//! silence.
//!
//! State per channel: 2048 + 120 signal words (the synthesis buffer, which the post-filter
//! reads back up to 1026 samples), the de-emphasis memory, and three sets of 21 band log
//! energies.
const std = @import("std");
const t = @import("tables.zig");
const fx = @import("../fx.zig");
const range = @import("../range.zig");
const rate = @import("rate.zig");
const energy = @import("energy.zig");
const bands = @import("bands.zig");
const mdct = @import("mdct.zig");
const postfilter = @import("postfilter.zig");
const vq = @import("vq.zig");

const Word = fx.Word;
const Acc = fx.Acc;
const nb = t.nb_ebands;
const bitres = range.bitres;
pub const decode_buffer_size = 2048;
const mem_len = decode_buffer_size + t.overlap;

pub const Decoder = struct {
    /// Output channels (CC) and the current frame's coded channels (C).
    channels: u2,
    stream_channels: u2,
    start: usize = 0,
    end: usize = nb,
    disable_inv: bool,
    /// The range state at the end of the last frame (st->rng).
    rng: u32 = 0,
    postfilter_period: i32 = 0,
    postfilter_period_old: i32 = 0,
    postfilter_gain: Word = 0,
    postfilter_gain_old: Word = 0,
    postfilter_tapset: usize = 0,
    postfilter_tapset_old: usize = 0,
    preemph_mem: [2]Word = .{ 0, 0 },
    decode_mem: [2][mem_len]Word = @splat(@splat(0)),
    old_ebands: energy.Bands = @splat(0),
    old_loge: energy.Bands = @splat(-28 << 10),
    old_loge2: energy.Bands = @splat(-28 << 10),

    pub fn init(channels: u2) Decoder {
        return .{ .channels = channels, .stream_channels = channels, .disable_inv = channels == 1 };
    }

    /// OPUS_RESET_STATE: everything from the range state on.
    pub fn reset(self: *Decoder) void {
        const keep = .{ self.channels, self.stream_channels, self.start, self.end, self.disable_inv };
        self.* = init(keep[0]);
        self.stream_channels = keep[1];
        self.start = keep[2];
        self.end = keep[3];
    }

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

    /// Decodes one CELT frame of `n` samples (120 << LM) from `dec` (a frame of `len` bytes)
    /// into interleaved 16-bit PCM over `channels`; with `accum` the PCM is added to what `pcm`
    /// holds (hybrid: the SILK layer's output), saturating.
    pub fn decode(self: *Decoder, dec: *range.Decoder, len: usize, n: usize, pcm: []i16, accum: bool) void {
        const cc: usize = self.channels;
        const c: u2 = self.stream_channels;
        var lm: u2 = 0;
        while ((@as(usize, t.short_mdct_size) << lm) != n) lm += 1;
        const start = self.start;
        const end = self.end;
        const eff_end = @min(end, nb);
        const old = &self.old_ebands;
        if (c == 1) {
            for (0..nb) |i| old[i] = @max(old[i], old[nb + i]);
        }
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
        var postfilter_gain: Word = 0;
        var postfilter_pitch: i32 = 0;
        var postfilter_tapset: usize = 0;
        if (start == 0 and tell + 16 <= total_bits0) {
            if (dec.bitLogp(1)) {
                const octave: u5 = @intCast(dec.uint(6));
                postfilter_pitch = (@as(i32, 16) << octave) + @as(i32, @intCast(dec.bits(4 + octave))) - 1;
                const qg: i32 = @intCast(dec.bits(3));
                if (dec.tell() + 2 <= total_bits0) postfilter_tapset = dec.icdf(&t.tapset_icdf, 2);
                postfilter_gain = fx.w(3072 * (qg + 1)); // 0.09375 in Q15
            }
            tell = dec.tell();
        }
        var transient = false;
        if (lm > 0 and tell + 3 <= total_bits0) {
            transient = dec.bitLogp(3);
            tell = dec.tell();
        }
        const intra = if (tell + 3 <= total_bits0) dec.bitLogp(3) else false;
        energy.unquantCoarse(start, end, old, intra, dec, c, lm);
        var tf_res: [nb]i32 = @splat(0);
        tfDecode(start, end, transient, &tf_res, lm, dec);
        tell = dec.tell();
        var spread: u32 = vq.spread_normal;
        if (tell + 4 <= total_bits0) spread = dec.icdf(&t.spread_icdf, 5);
        var cap: [nb]i32 = undefined;
        rate.initCaps(&cap, lm, c);
        var offsets: [nb]i32 = @splat(0);
        var dynalloc_logp: u5 = 6;
        var total_bits: i32 = total_bits0 << bitres;
        var tellf: i32 = @intCast(dec.tellFrac());
        for (start..end) |i| {
            const width: i32 = @as(i32, c) * rate.width(i) << lm;
            const quanta: i32 = @min(width << bitres, @max(6 << bitres, width));
            var loop_logp = dynalloc_logp;
            var boost: i32 = 0;
            while (tellf + (@as(i32, loop_logp) << bitres) < total_bits and boost < cap[i]) {
                const flag = dec.bitLogp(loop_logp);
                tellf = @intCast(dec.tellFrac());
                if (!flag) break;
                boost += quanta;
                total_bits -= quanta;
                loop_logp = 1;
            }
            offsets[i] = boost;
            if (boost > 0) dynalloc_logp = @max(2, dynalloc_logp - 1);
        }
        const alloc_trim: i32 = if (tellf + (6 << bitres) <= total_bits) @intCast(dec.icdf(&t.trim_icdf, 7)) else 5;
        var bits: i32 = (total_bits0 << bitres) - @as(i32, @intCast(dec.tellFrac())) - 1;
        const anti_collapse_rsv: i32 = if (transient and lm >= 2 and bits >= (@as(i32, lm) + 2) << bitres) 1 << bitres else 0;
        bits -= anti_collapse_rsv;
        const alloc = rate.compute(start, end, &offsets, &cap, alloc_trim, bits, c, lm, dec);
        energy.unquantFine(start, end, old, &alloc.fine_quant, dec, c);
        for (0..cc) |ch| {
            const mem = &self.decode_mem[ch];
            std.mem.copyForwards(Word, mem[0 .. mem_len - n], mem[n..mem_len]);
        }
        var collapse_masks: [2 * nb]u8 = @splat(0);
        var x_buf: [2 * 960]Word = @splat(0);
        const xs = x_buf[0..n];
        const ys: ?[]Word = if (c == 2) x_buf[n .. 2 * n] else null;
        bands.quantAll(.{
            .start = start,
            .end = end,
            .x = xs,
            .y = ys,
            .collapse_masks = collapse_masks[0 .. @as(usize, c) * nb],
            .pulses = &alloc.pulses,
            .short_blocks = transient,
            .spread = spread,
            .dual_stereo = alloc.dual_stereo,
            .intensity = alloc.intensity,
            .tf_res = &tf_res,
            .total_bits = @as(i32, @intCast(len * (8 << bitres))) - anti_collapse_rsv,
            .balance = alloc.balance,
            .lm = lm,
            .coded_bands = alloc.coded_bands,
            .disable_inv = self.disable_inv,
        }, dec, &self.rng);
        var anti_collapse_on = false;
        if (anti_collapse_rsv > 0) anti_collapse_on = dec.bits(1) != 0;
        energy.unquantFinalise(start, end, old, &alloc.fine_quant, &alloc.fine_priority, @as(i32, @intCast(len * 8)) - dec.tell(), dec, c);
        if (anti_collapse_on) bands.antiCollapse(&x_buf, &collapse_masks, lm, c, n, start, end, old, &self.old_loge, &self.old_loge2, &alloc.pulses, self.rng);
        if (silence) {
            for (old) |*e| e.* = -28 << 10;
        }
        self.synthesis(x_buf[0 .. @as(usize, c) * n], c, transient, lm, n, eff_end, silence);
        for (0..cc) |ch| {
            const mem = &self.decode_mem[ch];
            const at = decode_buffer_size - n;
            self.postfilter_period = @max(self.postfilter_period, postfilter.min_period);
            self.postfilter_period_old = @max(self.postfilter_period_old, postfilter.min_period);
            postfilter.comb(mem, at, self.postfilter_period_old, self.postfilter_period, t.short_mdct_size, self.postfilter_gain_old, self.postfilter_gain, self.postfilter_tapset_old, self.postfilter_tapset, t.overlap);
            if (lm != 0) postfilter.comb(mem, at + t.short_mdct_size, self.postfilter_period, postfilter_pitch, n - t.short_mdct_size, self.postfilter_gain, postfilter_gain, self.postfilter_tapset, postfilter_tapset, t.overlap);
        }
        self.postfilter_period_old = self.postfilter_period;
        self.postfilter_gain_old = self.postfilter_gain;
        self.postfilter_tapset_old = self.postfilter_tapset;
        self.postfilter_period = postfilter_pitch;
        self.postfilter_gain = postfilter_gain;
        self.postfilter_tapset = postfilter_tapset;
        if (lm != 0) {
            self.postfilter_period_old = self.postfilter_period;
            self.postfilter_gain_old = self.postfilter_gain;
            self.postfilter_tapset_old = self.postfilter_tapset;
        }
        if (c == 1) @memcpy(old[nb .. 2 * nb], old[0..nb]);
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
        self.deemphasis(n, pcm, accum);
    }

    /// Denormalisation, the inverse MDCTs (one or 2^LM short ones) and SIG_SAT.
    fn synthesis(self: *Decoder, x: []const Word, c: u2, transient: bool, lm: u2, n: usize, eff_end: usize, silence: bool) void {
        const cc: usize = self.channels;
        const mm: usize = @as(usize, 1) << lm;
        const b: usize = if (transient) mm else 1;
        const nbk: usize = if (transient) t.short_mdct_size else @as(usize, t.short_mdct_size) << lm;
        const shift: usize = if (transient) t.max_lm else t.max_lm - lm;
        var freq: [960]Word = undefined;
        var freq2: [960]Word = undefined;
        const at = decode_buffer_size - n;
        if (cc == 2 and c == 1) {
            const e = bands.denormalise(x[0..n], &freq, &self.old_ebands, self.start, eff_end, mm, silence);
            for (0..2) |ch| for (0..b) |k| mdct.backward(freq[k..], e, b, self.decode_mem[ch][at + nbk * k ..], shift);
        } else if (cc == 1 and c == 2) {
            // downmix: (L + R) / 2 in the coefficient domain, each side halved at the larger
            // of the two exponents
            const e1 = bands.denormalise(x[0..n], &freq, &self.old_ebands, self.start, eff_end, mm, silence);
            const e2 = bands.denormalise(x[n .. 2 * n], &freq2, self.old_ebands[nb..], self.start, eff_end, mm, silence);
            const e = @max(e1, e2);
            for (0..n) |i| {
                const a = fx.shr(freq[i], e - e1 + 1);
                const bb = fx.shr(freq2[i], e - e2 + 1);
                freq[i] = fx.w(a + bb);
            }
            for (0..b) |k| mdct.backward(freq[k..], e, b, self.decode_mem[0][at + nbk * k ..], shift);
        } else {
            for (0..cc) |ch| {
                const e = bands.denormalise(x[ch * n .. (ch + 1) * n], &freq, self.old_ebands[ch * nb ..], self.start, eff_end, mm, silence);
                for (0..b) |k| mdct.backward(freq[k..], e, b, self.decode_mem[ch][at + nbk * k ..], shift);
            }
        }
        for (0..cc) |ch| {
            for (self.decode_mem[ch][at .. at + n]) |*v| v.* = fx.w(fx.satTo(v.*, mdct.sig_sat));
        }
    }

    fn deemphasis(self: *Decoder, n: usize, pcm: []i16, accum: bool) void {
        const cc: usize = self.channels;
        const coef: Word = fx.w(t.preemph);
        for (0..cc) |ch| {
            var m = self.preemph_mem[ch];
            const x = self.decode_mem[ch][decode_buffer_size - n .. decode_buffer_size];
            for (0..n) |j| {
                const tmp = fx.sat(@as(Acc, x[j]) + m);
                m = fx.w(fx.mulRnd(coef, tmp, 15));
                const s = fx.sat16(fx.pshr(tmp, mdct.sig_shift));
                const o = &pcm[j * cc + ch];
                o.* = if (accum) fx.sat16(@as(i32, o.*) + s) else s;
            }
            self.preemph_mem[ch] = m;
        }
    }
};
