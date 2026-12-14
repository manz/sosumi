//! SILK synthesis (RFC 6716 §4.2.7.9), after libopus silk/decode_core.c and
//! LPC_analysis_filter.c, bit-exact.
//!
//! libopus runs the long-term and short-term filters on the gain-normalised residual in Q14,
//! 32-bit. A PCM-domain rearrangement in single words was tried first: the LPC filter's DC
//! gain (up to about 100) amplifies the different rounding into errors of tens of LSBs
//! against libopus (and so against the RFC references and libopus-based decoders), so the
//! state stays libopus's. Each 32-bit state value is two words; each filter tap
//! (silk_SMLAWB, 32 x 16) is two 16 x 16 partial products in the accumulator (wide.zig).
//! The per-subframe gain change costs one 32 / 16 division (silk_DIV32_varQ) and one
//! inverse (silk_INVERSE32_varQ), each a restoring division plus a refinement.
//!
//! Buffers: 480 int16 of output history, 16 two-word LPC states (persistent); per frame 640
//! two-word long-term residuals, 320 two-word excitation values, 320 int16 re-whitened.
const std = @import("std");
const fx = @import("../fx.zig");
const t = @import("tables.zig");
const p = @import("params.zig");
const wide = @import("wide.zig");

const Acc = fx.Acc;

/// libopus's MAX_FRAME_LENGTH + 2 MAX_SUB_FRAME_LENGTH: 20 ms of history plus 10 ms.
pub const out_buf_len = 480;

pub const State = struct {
    /// Past output, for re-whitening the long-term predictor's history.
    out_buf: [out_buf_len]i16 = @splat(0),
    /// LPC synthesis memory, normalised residual domain, Q14.
    slpc_q14: [p.max_lpc_order]i32 = @splat(0),
    prev_gain_q16: i32 = 65536,
};

/// silk_RAND, the 32-bit LCG, as three 16 x 16 products (only its sign is used).
fn rand(seed: u32) u32 {
    const m_lo: fx.Word = 196314165 & 0xffff;
    const m_hi: fx.Word = 196314165 >> 16;
    const lo: fx.Word = @intCast(seed & 0xffff);
    const hi: fx.Word = @intCast(seed >> 16);
    const p0: u32 = @intCast(fx.mul(lo, m_lo));
    const mid: u48 = @bitCast(fx.mul(hi, m_lo) + fx.mul(lo, m_hi));
    const p1: u32 = @truncate(mid);
    return 907633515 +% p0 +% (p1 << 16);
}

/// silk_DIV32_varQ: about (a << qres) / b, as libopus computes it.
fn div32VarQ(a: i32, b: i32, comptime qres: i32) i32 {
    const a_headrm: i32 = @as(i32, @clz(@abs(a))) - 1;
    const a_nrm0: i32 = a << @intCast(a_headrm);
    const b_headrm: i32 = @as(i32, @clz(@abs(b))) - 1;
    const b_nrm: i32 = b << @intCast(b_headrm);
    const b_inv = wide.div32(std.math.maxInt(i32) >> 2, b_nrm >> 16);
    var result = wide.smulwb(a_nrm0, b_inv);
    const corr: u32 = @bitCast(wide.smmul(b_nrm, result));
    const a_nrm = a_nrm0 -% @as(i32, @bitCast(corr << 3));
    result = wide.smlawb(result, a_nrm, b_inv);
    const lshift = 29 + a_headrm - b_headrm - qres;
    if (lshift < 0) {
        const sh: u5 = @intCast(-lshift);
        const lo = @as(i32, std.math.minInt(i32)) >> sh;
        const hi = @as(i32, std.math.maxInt(i32)) >> sh;
        return std.math.clamp(result, lo, hi) << sh;
    }
    if (lshift < 32) return result >> @intCast(lshift);
    return 0;
}

/// silk_LSHIFT: wraps, as libopus's int arithmetic does on the streams that reach it.
fn shl(a: i32, comptime s: u5) i32 {
    return @bitCast(@as(u32, @bitCast(a)) << s);
}

fn lshiftSat32(a: i32, comptime s: u5) i32 {
    const lo = @as(i32, std.math.minInt(i32)) >> s;
    const hi = @as(i32, std.math.maxInt(i32)) >> s;
    return std.math.clamp(a, lo, hi) << s;
}

/// One frame: `xq` gets frame_length samples.
pub fn decode(
    st: *State,
    ps: *const p.State,
    ix: *const p.Indices,
    ctl: *p.Control,
    pulses: []const i16,
    xq: []i16,
    subfr_length: usize,
    ltp_mem_length: usize,
) void {
    const frame_length = subfr_length * ps.nb_subfr;
    const order = ps.lpc_order;
    const offset_q10: i32 = t.quant_offsets_q10[2 * (@as(usize, @intFromEnum(ix.signal_type)) >> 1) + ix.quant_offset_type];
    const interp = ix.nlsf_interp_q2 < 4;
    var exc: [p.max_frame_length]i32 = undefined;
    var seed: u32 = ix.seed;
    for (0..frame_length) |i| {
        seed = rand(seed);
        var e: i32 = shl(pulses[i], 14);
        if (e > 0) e -= 80 << 4 else if (e < 0) e += 80 << 4;
        e += offset_q10 << 4;
        if (@as(i32, @bitCast(seed)) < 0) e = -e;
        exc[i] = e;
        seed +%= @bitCast(@as(i32, pulses[i]));
    }
    var sltp_q15: [320 + p.max_frame_length]i32 = undefined;
    var slpc: [p.max_frame_length / 4 + p.max_lpc_order]i32 = undefined;
    @memcpy(slpc[0..p.max_lpc_order], &st.slpc_q14);
    var hist_idx = ltp_mem_length;
    var lag: usize = 0;
    for (0..ps.nb_subfr) |k| {
        const a_q12 = ctl.pred_coef_q12[k >> 1][0..order];
        const b_q14 = ctl.ltp_coef_q14[k * p.ltp_order ..][0..p.ltp_order];
        const gain = ctl.gains_q16[k];
        const gain_q10 = gain >> 6;
        var inv_gain_q31 = wide.inverse32VarQ(gain, 47);
        var gain_adj_q16: i32 = 1 << 16;
        if (gain != st.prev_gain_q16) {
            gain_adj_q16 = div32VarQ(st.prev_gain_q16, gain, 16);
            for (slpc[0..p.max_lpc_order]) |*s| s.* = wide.smulww(gain_adj_q16, s.*);
        }
        st.prev_gain_q16 = gain;
        var res: [p.max_frame_length / 4]i32 = undefined;
        const exc_k = exc[k * subfr_length ..][0..subfr_length];
        if (ix.signal_type == .voiced) {
            lag = @intCast(ctl.pitch_l[k]);
            if (k == 0 or (k == 2 and interp)) {
                const start = ltp_mem_length - lag - order - p.ltp_order / 2;
                if (k == 2) @memcpy(st.out_buf[ltp_mem_length..][0 .. 2 * subfr_length], xq[0 .. 2 * subfr_length]);
                var sltp: [320]i16 = undefined;
                analysisFilter(sltp[start..ltp_mem_length], st.out_buf[start + k * subfr_length ..][0 .. ltp_mem_length - start], a_q12);
                if (k == 0) inv_gain_q31 = shl(wide.smulwb(inv_gain_q31, ctl.ltp_scale_q14), 2);
                for (0..lag + p.ltp_order / 2) |i| {
                    sltp_q15[hist_idx - i - 1] = wide.smulwb(inv_gain_q31, sltp[ltp_mem_length - i - 1]);
                }
            } else if (gain_adj_q16 != 1 << 16) {
                for (0..lag + p.ltp_order / 2) |i| {
                    const s = &sltp_q15[hist_idx - i - 1];
                    s.* = wide.smulww(gain_adj_q16, s.*);
                }
            }
            for (0..subfr_length) |i| {
                const at = hist_idx - lag + p.ltp_order / 2;
                var pred: i32 = 2;
                for (0..p.ltp_order) |j| pred = wide.smlawb(pred, sltp_q15[at - j], b_q14[j]);
                res[i] = exc_k[i] +% shl(pred, 1);
                sltp_q15[hist_idx] = shl(res[i], 1);
                hist_idx += 1;
            }
        } else {
            @memcpy(res[0..subfr_length], exc_k);
        }
        for (0..subfr_length) |i| {
            var pred: i32 = @intCast(order >> 1);
            for (0..order) |j| pred = wide.smlawb(pred, slpc[p.max_lpc_order + i - 1 - j], a_q12[j]);
            const s = wide.addSat32(res[i], lshiftSat32(pred, 4));
            slpc[p.max_lpc_order + i] = s;
            xq[k * subfr_length + i] = wide.sat16(wide.rshiftRound(wide.smulww(s, gain_q10), 8));
        }
        std.mem.copyForwards(i32, slpc[0..p.max_lpc_order], slpc[subfr_length..][0..p.max_lpc_order]);
    }
    @memcpy(&st.slpc_q14, slpc[0..p.max_lpc_order]);
}

/// silk_LPC_analysis_filter on int16: out[i] = in[i] - sum a[j] in[i - 1 - j], Q12 rounded
/// and saturated; the first `order` outputs are zero.
fn analysisFilter(out: []i16, in: []const i16, a_q12: []const i16) void {
    const d = a_q12.len;
    for (d..in.len) |ix| {
        var acc: Acc = 0;
        for (0..d) |j| acc += fx.mul(in[ix - 1 - j], a_q12[j]);
        const v = (@as(Acc, in[ix]) << 12) - acc;
        out[ix] = fx.sat16(wide.rshiftRound(@intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32))), 12));
    }
    @memset(out[0..d], 0);
}

test "rand is libopus's LCG" {
    var s: u32 = 3;
    var r: u32 = 3;
    for (0..1000) |_| {
        s = rand(s);
        r = 907633515 +% r *% 196314165;
        try std.testing.expectEqual(r, s);
    }
}
