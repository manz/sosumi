//! The SILK layer (RFC 6716 §4.2), after libopus silk/dec_API.c silk_Decode, decode_frame.c,
//! decoder_set_fs.c, init_decoder.c, stereo_decode_pred.c and stereo_MS_to_LR.c. No loss
//! concealment or comfort noise: with every frame present libopus's PLC and CNG leave the
//! output untouched, so they are left out. LBRR (in-band FEC) data is parsed and skipped.
//!
//! Buffers per channel: 480 output samples of history, 16 two-word LPC states, 16 NLSFs, a
//! resampler; per call 320 pulses and 322 samples per channel at the internal rate.
const std = @import("std");
const fx = @import("../fx.zig");
const range = @import("../range.zig");
const t = @import("tables.zig");
const p = @import("params.zig");
const core = @import("core.zig");
const wide = @import("wide.zig");
const Resampler = @import("../resampler.zig").Resampler;

pub const Control = struct {
    internal_channels: u2,
    internal_rate: u32,
    payload_ms: usize,
    first_frame: bool,
};

const Channel = struct {
    ps: p.State,
    core: core.State = .{},
    ix: p.Indices = .{},
    fs_khz: u8 = 0,
    subfr_length: usize = 0,
    frame_length: usize = 0,
    ltp_mem_length: usize = 0,
    lag_prev: i32 = 100,
    prev_signal_type: p.SignalType = .inactive,
    n_frames_decoded: usize = 0,
    n_frames_per_packet: usize = 1,
    vad_flags: [3]bool = @splat(false),
    lbrr_flags: [3]bool = @splat(false),
    resampler: Resampler = Resampler.init(16000),

    fn init() Channel {
        return .{ .ps = .{
            .fs_khz = 0,
            .nb_subfr = 4,
            .lpc_order = 16,
            .cb = &t.nlsf_cb_wb,
            .pitch_contour_icdf = &t.pitch_contour_icdf,
            .pitch_lag_low_bits_icdf = &t.uniform8_icdf,
        } };
    }

    /// silk_decoder_set_fs (output always 48 kHz).
    fn setFs(self: *Channel, fs_khz: u8) void {
        self.subfr_length = 5 * @as(usize, fs_khz);
        const frame_length = self.ps.nb_subfr * self.subfr_length;
        if (self.fs_khz != fs_khz) self.resampler = Resampler.init(@as(u32, fs_khz) * 1000);
        if (self.fs_khz != fs_khz or frame_length != self.frame_length) {
            const four = self.ps.nb_subfr == 4;
            self.ps.pitch_contour_icdf = if (fs_khz == 8)
                (if (four) &t.pitch_contour_nb_icdf else &t.pitch_contour_10ms_nb_icdf)
            else
                (if (four) &t.pitch_contour_icdf else &t.pitch_contour_10ms_icdf);
            if (self.fs_khz != fs_khz) {
                self.ltp_mem_length = 20 * @as(usize, fs_khz);
                if (fs_khz == 16) {
                    self.ps.lpc_order = 16;
                    self.ps.cb = &t.nlsf_cb_wb;
                    self.ps.pitch_lag_low_bits_icdf = &t.uniform8_icdf;
                } else {
                    self.ps.lpc_order = 10;
                    self.ps.cb = &t.nlsf_cb_nb_mb;
                    self.ps.pitch_lag_low_bits_icdf = if (fs_khz == 12) &t.uniform6_icdf else &t.uniform4_icdf;
                }
                self.ps.first_frame_after_reset = true;
                self.lag_prev = 100;
                self.ps.last_gain_index = 10;
                self.prev_signal_type = .inactive;
                self.core.out_buf = @splat(0);
                self.core.slpc_q14 = @splat(0);
            }
            self.fs_khz = fs_khz;
            self.ps.fs_khz = fs_khz;
            self.frame_length = frame_length;
        }
    }

    /// silk_decode_frame without loss: one 10 or 20 ms frame into `out`.
    fn decodeFrame(self: *Channel, dec: *range.Decoder, out: []i16, cond: p.CondCoding) void {
        const l = self.frame_length;
        var pulses: [p.max_frame_length]i16 = undefined;
        p.decodeIndices(&self.ps, &self.ix, dec, self.vad_flags[self.n_frames_decoded], cond);
        p.decodePulses(dec, &pulses, self.ix.signal_type, self.ix.quant_offset_type, l);
        var ctl: p.Control = .{};
        p.decodeParameters(&self.ps, &self.ix, &ctl, cond);
        core.decode(&self.core, &self.ps, &self.ix, &ctl, &pulses, out[0..l], self.subfr_length, self.ltp_mem_length);
        const mv = self.ltp_mem_length - l;
        std.mem.copyForwards(i16, self.core.out_buf[0..mv], self.core.out_buf[l..][0..mv]);
        @memcpy(self.core.out_buf[mv..][0..l], out[0..l]);
        self.prev_signal_type = self.ix.signal_type;
        self.ps.first_frame_after_reset = false;
        self.lag_prev = ctl.pitch_l[self.ps.nb_subfr - 1];
    }

    /// Parses one LBRR frame and drops it (its indices still update the delta coding state,
    /// as in libopus).
    fn skipLbrr(self: *Channel, dec: *range.Decoder, cond: p.CondCoding) void {
        var ix: p.Indices = .{};
        var pulses: [p.max_frame_length]i16 = undefined;
        p.decodeIndices(&self.ps, &ix, dec, true, cond);
        p.decodePulses(dec, &pulses, ix.signal_type, ix.quant_offset_type, self.frame_length);
    }
};

const Stereo = struct {
    pred_prev_q13: [2]i32 = .{ 0, 0 },
    s_mid: [2]i16 = .{ 0, 0 },
    s_side: [2]i16 = .{ 0, 0 },
};

fn decodeStereoPred(dec: *range.Decoder, pred: *[2]i32) void {
    const n0 = dec.icdf(&t.stereo_pred_joint_icdf, 8);
    var ix: [2][3]usize = undefined;
    ix[0][2] = (n0 * 52) >> 8; // n0 / 5 for n0 < 25
    ix[1][2] = n0 - 5 * ix[0][2];
    for (0..2) |n| {
        ix[n][0] = dec.icdf(&t.uniform3_icdf, 8);
        ix[n][1] = dec.icdf(&t.uniform5_icdf, 8);
    }
    for (0..2) |n| {
        ix[n][0] += 3 * ix[n][2];
        const low: i32 = t.stereo_pred_quant_q13[ix[n][0]];
        const step: i32 = @truncate(fx.mul(fx.w(t.stereo_pred_quant_q13[ix[n][0] + 1] - low), 6554) >> 16); // 0.5 / 5 in Q16
        pred[n] = low + step * @as(i32, @intCast(2 * ix[n][1] + 1));
    }
    pred[0] -= pred[1];
}

/// silk_stereo_MS_to_LR on buffers holding two samples of history then `n` samples.
fn msToLr(st: *Stereo, x1: []i16, x2: []i16, pred: [2]i32, fs_khz: u8, n: usize) void {
    x1[0..2].* = st.s_mid;
    x2[0..2].* = st.s_side;
    st.s_mid = x1[n..][0..2].*;
    st.s_side = x2[n..][0..2].*;
    var p0 = st.pred_prev_q13[0];
    var p1 = st.pred_prev_q13[1];
    const interp = 8 * @as(usize, fs_khz);
    const denom: i32 = switch (fs_khz) { // 65536 / (8 fs_khz)
        8 => 1024,
        12 => 682,
        else => 512,
    };
    const d0: i32 = @truncate((fx.mul(fx.w(pred[0] - p0), fx.w(denom)) + (1 << 15)) >> 16);
    const d1: i32 = @truncate((fx.mul(fx.w(pred[1] - p1), fx.w(denom)) + (1 << 15)) >> 16);
    for (0..n) |i| {
        if (i < interp) {
            p0 += d0;
            p1 += d1;
        } else if (i == interp) {
            p0 = pred[0];
            p1 = pred[1];
        }
        // libopus: sum << 9 then SMLAWB, which is sum * pred >> 7 exactly
        const sum: i32 = @as(i32, x1[i]) + x1[i + 2] + 2 * @as(i32, x1[i + 1]);
        var acc: fx.Acc = (@as(fx.Acc, x2[i + 1]) << 8) + (fx.mul(fx.w(sum), fx.w(p0)) >> 7);
        acc += fx.mul(x1[i + 1], fx.w(p1)) >> 5;
        x2[i + 1] = fx.sat16(fx.pshr(acc, 8));
    }
    st.pred_prev_q13 = pred;
    for (0..n) |i| {
        const s: i32 = @as(i32, x1[i + 1]) + x2[i + 1];
        const d: i32 = @as(i32, x1[i + 1]) - x2[i + 1];
        x1[i + 1] = wide.sat16(s);
        x2[i + 1] = wide.sat16(d);
    }
}

pub const Decoder = struct {
    channels: u2,
    ch: [2]Channel = .{ Channel.init(), Channel.init() },
    stereo: Stereo = .{},
    channels_internal: u2 = 1,
    channels_api: u2 = 1,
    prev_decode_only_middle: bool = false,

    pub fn init(channels: u2) Decoder {
        return .{ .channels = channels };
    }

    /// silk_ResetDecoder.
    pub fn reset(self: *Decoder) void {
        self.ch = .{ Channel.init(), Channel.init() };
        self.stereo = .{};
        self.prev_decode_only_middle = false;
    }

    /// One silk_Decode call: a 10 or 20 ms frame, resampled to 48 kHz and written interleaved
    /// over `channels`. Returns samples per channel.
    pub fn decode(self: *Decoder, ctl: Control, dec: *range.Decoder, out: []i16) error{InvalidFrame}!usize {
        const nci: usize = ctl.internal_channels;
        const cc: usize = self.channels;
        if (ctl.first_frame) {
            for (self.ch[0..nci]) |*c| c.n_frames_decoded = 0;
        }
        if (nci > self.channels_internal) self.ch[1] = Channel.init();
        const stereo_to_mono = nci == 1 and self.channels_internal == 2 and ctl.internal_rate == 1000 * @as(u32, self.ch[0].fs_khz);
        if (self.ch[0].n_frames_decoded == 0) {
            for (self.ch[0..nci]) |*c| {
                switch (ctl.payload_ms) {
                    10 => {
                        c.n_frames_per_packet = 1;
                        c.ps.nb_subfr = 2;
                    },
                    20 => {
                        c.n_frames_per_packet = 1;
                        c.ps.nb_subfr = 4;
                    },
                    40 => {
                        c.n_frames_per_packet = 2;
                        c.ps.nb_subfr = 4;
                    },
                    60 => {
                        c.n_frames_per_packet = 3;
                        c.ps.nb_subfr = 4;
                    },
                    else => return error.InvalidFrame,
                }
                const fs_khz: u8 = @intCast((ctl.internal_rate >> 10) + 1);
                c.setFs(fs_khz);
            }
        }
        if (cc == 2 and nci == 2 and (self.channels_api == 1 or self.channels_internal == 1)) {
            self.stereo.pred_prev_q13 = .{ 0, 0 };
            self.stereo.s_side = .{ 0, 0 };
            self.ch[1].resampler = self.ch[0].resampler;
        }
        self.channels_api = self.channels;
        self.channels_internal = ctl.internal_channels;
        if (self.ch[0].n_frames_decoded == 0) {
            for (self.ch[0..nci]) |*c| {
                for (0..c.n_frames_per_packet) |i| c.vad_flags[i] = dec.bitLogp(1);
                c.lbrr_flags = @splat(false);
                const lbrr = dec.bitLogp(1);
                if (lbrr) {
                    if (c.n_frames_per_packet == 1) {
                        c.lbrr_flags[0] = true;
                    } else {
                        const tab: []const u8 = if (c.n_frames_per_packet == 2) &t.lbrr_flags_2_icdf else &t.lbrr_flags_3_icdf;
                        const sym = dec.icdf(tab, 8) + 1;
                        for (0..c.n_frames_per_packet) |i| c.lbrr_flags[i] = (sym >> @intCast(i)) & 1 != 0;
                    }
                }
            }
            for (0..self.ch[0].n_frames_per_packet) |i| {
                for (0..nci) |n| {
                    if (!self.ch[n].lbrr_flags[i]) continue;
                    if (nci == 2 and n == 0) {
                        var pred: [2]i32 = undefined;
                        decodeStereoPred(dec, &pred);
                        if (!self.ch[1].lbrr_flags[i]) _ = dec.icdf(&t.stereo_only_code_mid_icdf, 8);
                    }
                    const cond: p.CondCoding = if (i > 0 and self.ch[n].lbrr_flags[i - 1]) .conditionally else .independently;
                    self.ch[n].skipLbrr(dec, cond);
                }
            }
        }
        var pred: [2]i32 = .{ 0, 0 };
        var only_middle = false;
        if (nci == 2) {
            decodeStereoPred(dec, &pred);
            if (!self.ch[1].vad_flags[self.ch[0].n_frames_decoded]) only_middle = dec.icdf(&t.stereo_only_code_mid_icdf, 8) != 0;
        }
        if (nci == 2 and !only_middle and self.prev_decode_only_middle) {
            const c = &self.ch[1];
            c.core.out_buf = @splat(0);
            c.core.slpc_q14 = @splat(0);
            c.lag_prev = 100;
            c.ps.last_gain_index = 10;
            c.prev_signal_type = .inactive;
            c.ps.first_frame_after_reset = true;
        }
        const l = self.ch[0].frame_length;
        var buf: [2][p.max_frame_length + 2]i16 = undefined;
        for (0..nci) |n| {
            if (n == 0 or !only_middle) {
                const frame_index = @as(isize, @intCast(self.ch[0].n_frames_decoded)) - @as(isize, @intCast(n));
                const cond: p.CondCoding = if (frame_index <= 0)
                    .independently
                else if (n > 0 and self.prev_decode_only_middle)
                    .independently_no_ltp_scaling
                else
                    .conditionally;
                self.ch[n].decodeFrame(dec, buf[n][2..], cond);
            } else {
                @memset(buf[n][2 .. 2 + l], 0);
            }
            self.ch[n].n_frames_decoded += 1;
        }
        if (cc == 2 and nci == 2) {
            msToLr(&self.stereo, &buf[0], &buf[1], pred, self.ch[0].fs_khz, l);
        } else {
            buf[0][0..2].* = self.stereo.s_mid;
            self.stereo.s_mid = buf[0][l..][0..2].*;
        }
        const n_out = self.ch[0].ps.nb_subfr * 240; // 5 ms subframes at 48 kHz
        var res: [960]i16 = undefined;
        for (0..@min(cc, nci)) |n| {
            _ = self.ch[n].resampler.run(&res, buf[n][1 .. 1 + l]);
            for (0..n_out) |i| out[i * cc + n] = res[i];
        }
        if (cc == 2 and nci == 1) {
            if (stereo_to_mono) {
                _ = self.ch[1].resampler.run(&res, buf[0][1 .. 1 + l]);
                for (0..n_out) |i| out[2 * i + 1] = res[i];
            } else {
                for (0..n_out) |i| out[2 * i + 1] = out[2 * i];
            }
        }
        self.prev_decode_only_middle = only_middle;
        return n_out;
    }
};
