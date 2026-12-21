//! SILK frame parameters (RFC 6716 §4.2.7), after libopus silk/decode_indices.c,
//! decode_pulses.c, shell_coder.c, code_signs.c, gain_quant.c, log2lin.c, NLSF_unpack.c,
//! NLSF_decode.c, NLSF_stabilize.c, NLSF2A.c, LPC_fit.c, LPC_inv_pred_gain.c, bwexpander_32.c,
//! decode_pitch.c and decode_parameters.c. Entropy decoding is exact; the LPC conversion keeps
//! libopus's 32-bit values as two-word quantities (wide.zig) and matches it bit for bit.
const std = @import("std");
const t = @import("tables.zig");
const fx = @import("../fx.zig");
const range = @import("../range.zig");
const wide = @import("wide.zig");

const Acc = fx.Acc;

pub const max_lpc_order = 16;
pub const ltp_order = 5;
pub const max_nb_subfr = 4;
pub const max_frame_length = 320;
const shell_len = 16;
const max_shell_blocks = max_frame_length / shell_len;

pub const SignalType = enum(u2) { inactive = 0, unvoiced = 1, voiced = 2 };

pub const CondCoding = enum { independently, independently_no_ltp_scaling, conditionally };

pub const Indices = struct {
    gains: [max_nb_subfr]i8 = @splat(0),
    lag: i16 = 0,
    ltp: [max_nb_subfr]i8 = @splat(0),
    nlsf: [max_lpc_order + 1]i8 = @splat(0),
    signal_type: SignalType = .inactive,
    quant_offset_type: u1 = 0,
    nlsf_interp_q2: i8 = 0,
    per_index: u2 = 0,
    ltp_scale_index: u2 = 0,
    contour: i8 = 0,
    seed: u2 = 0,
};

/// The per-channel state the parameter decode reads and updates.
pub const State = struct {
    fs_khz: u8,
    nb_subfr: usize,
    lpc_order: usize,
    cb: *const t.NlsfCb,
    pitch_contour_icdf: []const u8,
    pitch_lag_low_bits_icdf: []const u8,
    ec_prev_signal_type: SignalType = .inactive,
    ec_prev_lag_index: i16 = 0,
    last_gain_index: i8 = 10,
    prev_nlsf_q15: [max_lpc_order]i16 = @splat(0),
    first_frame_after_reset: bool = true,
};

pub fn decodeIndices(st: *State, ix: *Indices, dec: *range.Decoder, vad: bool, cond: CondCoding) void {
    const type_ix: u32 = if (vad) dec.icdf(&t.type_offset_vad_icdf, 8) + 2 else dec.icdf(&t.type_offset_no_vad_icdf, 8);
    ix.signal_type = @fromBackingInt(@intCast(type_ix >> 1));
    ix.quant_offset_type = @intCast(type_ix & 1);
    if (cond == .conditionally) {
        ix.gains[0] = @intCast(dec.icdf(&t.delta_gain_icdf, 8));
    } else {
        ix.gains[0] = @intCast(dec.icdf(&t.gain_icdf[type_ix >> 1], 8) << 3);
        ix.gains[0] += @intCast(dec.icdf(&t.uniform8_icdf, 8));
    }
    for (1..st.nb_subfr) |i| ix.gains[i] = @intCast(dec.icdf(&t.delta_gain_icdf, 8));
    const cb = st.cb;
    ix.nlsf[0] = @intCast(dec.icdf(cb.cb1_icdf[(type_ix >> 2) * cb.n_vectors ..], 8));
    var ec_ix: [max_lpc_order]usize = undefined;
    var pred_q8: [max_lpc_order]u8 = undefined;
    nlsfUnpack(&ec_ix, &pred_q8, cb, @intCast(ix.nlsf[0]));
    for (0..cb.order) |i| {
        var v: i32 = @intCast(dec.icdf(cb.ec_icdf[ec_ix[i]..], 8));
        if (v == 0) {
            v -= @intCast(dec.icdf(&t.nlsf_ext_icdf, 8));
        } else if (v == 8) v += @intCast(dec.icdf(&t.nlsf_ext_icdf, 8));
        ix.nlsf[i + 1] = @intCast(v - 4);
    }
    ix.nlsf_interp_q2 = if (st.nb_subfr == max_nb_subfr) @intCast(dec.icdf(&t.nlsf_interp_icdf, 8)) else 4;
    if (ix.signal_type == .voiced) {
        var absolute = true;
        if (cond == .conditionally and st.ec_prev_signal_type == .voiced) {
            const delta: i32 = @intCast(dec.icdf(&t.pitch_delta_icdf, 8));
            if (delta > 0) {
                ix.lag = @intCast(st.ec_prev_lag_index + delta - 9);
                absolute = false;
            }
        }
        if (absolute) {
            ix.lag = @intCast(dec.icdf(&t.pitch_lag_icdf, 8) * (st.fs_khz >> 1));
            ix.lag += @intCast(dec.icdf(st.pitch_lag_low_bits_icdf, 8));
        }
        st.ec_prev_lag_index = ix.lag;
        ix.contour = @intCast(dec.icdf(st.pitch_contour_icdf, 8));
        ix.per_index = @intCast(dec.icdf(&t.ltp_per_index_icdf, 8));
        for (0..st.nb_subfr) |k| ix.ltp[k] = @intCast(dec.icdf(t.ltp_gain_icdf[ix.per_index], 8));
        ix.ltp_scale_index = if (cond == .independently) @intCast(dec.icdf(&t.ltp_scale_icdf, 8)) else 0;
    }
    st.ec_prev_signal_type = ix.signal_type;
    ix.seed = @intCast(dec.icdf(&t.uniform4_icdf, 8));
}

fn decodeSplit(dec: *range.Decoder, p: i16, table: []const u8) [2]i16 {
    if (p <= 0) return .{ 0, 0 };
    const c: i16 = @intCast(dec.icdf(table[t.shell_offsets[@intCast(p)]..], 8));
    return .{ c, p - c };
}

fn shellDecoder(out: *[shell_len]i16, dec: *range.Decoder, pulses4: i16) void {
    var p3: [2]i16 = undefined;
    var p2: [4]i16 = undefined;
    var p1: [8]i16 = undefined;
    p3 = decodeSplit(dec, pulses4, &t.shell_table3);
    p2[0..2].* = decodeSplit(dec, p3[0], &t.shell_table2);
    p1[0..2].* = decodeSplit(dec, p2[0], &t.shell_table1);
    out[0..2].* = decodeSplit(dec, p1[0], &t.shell_table0);
    out[2..4].* = decodeSplit(dec, p1[1], &t.shell_table0);
    p1[2..4].* = decodeSplit(dec, p2[1], &t.shell_table1);
    out[4..6].* = decodeSplit(dec, p1[2], &t.shell_table0);
    out[6..8].* = decodeSplit(dec, p1[3], &t.shell_table0);
    p2[2..4].* = decodeSplit(dec, p3[1], &t.shell_table2);
    p1[4..6].* = decodeSplit(dec, p2[2], &t.shell_table1);
    out[8..10].* = decodeSplit(dec, p1[4], &t.shell_table0);
    out[10..12].* = decodeSplit(dec, p1[5], &t.shell_table0);
    p1[6..8].* = decodeSplit(dec, p2[3], &t.shell_table1);
    out[12..14].* = decodeSplit(dec, p1[6], &t.shell_table0);
    out[14..16].* = decodeSplit(dec, p1[7], &t.shell_table0);
}

/// The excitation pulses of one frame (silk_decode_pulses), signs included. `pulses` holds
/// frame_length rounded up to 16.
pub fn decodePulses(dec: *range.Decoder, pulses: []i16, signal_type: SignalType, quant_offset_type: u1, frame_length: usize) void {
    const rate_level = dec.icdf(t.rate_levels_icdf[9 * (@as(usize, @backingInt(signal_type)) >> 1) ..], 8);
    var iter = frame_length / shell_len;
    if (iter * shell_len < frame_length) iter += 1;
    var sum: [max_shell_blocks]i32 = undefined;
    var nls: [max_shell_blocks]u5 = undefined;
    for (0..iter) |i| {
        nls[i] = 0;
        sum[i] = @intCast(dec.icdf(t.pulses_per_block_icdf[18 * rate_level ..], 8));
        while (sum[i] == 17) {
            nls[i] += 1;
            const off: usize = 18 * 9 + @as(usize, @intFromBool(nls[i] == 10));
            sum[i] = @intCast(dec.icdf(t.pulses_per_block_icdf[off..], 8));
        }
    }
    for (0..iter) |i| {
        const blk = pulses[i * shell_len ..][0..shell_len];
        if (sum[i] > 0) shellDecoder(blk, dec, @intCast(sum[i])) else @memset(blk, 0);
    }
    for (0..iter) |i| {
        if (nls[i] == 0) continue;
        for (pulses[i * shell_len ..][0..shell_len]) |*p| {
            var q: i32 = p.*;
            for (0..nls[i]) |_| q = (q << 1) + @as(i32, @intCast(dec.icdf(&t.lsb_icdf, 8)));
            p.* = @intCast(q);
        }
        sum[i] |= @as(i32, nls[i]) << 5;
    }
    // signs
    const base: usize = 7 * (@as(usize, quant_offset_type) + (@as(usize, @backingInt(signal_type)) << 1));
    const blocks = (frame_length + shell_len / 2) >> 4;
    for (0..blocks) |i| {
        const p = sum[i];
        if (p <= 0) continue;
        const icdf = [2]u8{ t.sign_icdf[base + @min(@as(usize, @intCast(p & 0x1f)), 6)], 0 };
        for (pulses[i * shell_len ..][0..shell_len]) |*q| {
            if (q.* > 0) q.* *= @as(i16, @intCast(2 * dec.icdf(&icdf, 8))) - 1;
        }
    }
}

/// silk_log2lin: 2^(x / 128), x in [0, 3967), with libopus's quadratic for the fraction.
pub fn log2lin(x: i32) i32 {
    if (x < 0) return 0;
    if (x >= 3967) return std.math.maxInt(i32);
    const out: i32 = @as(i32, 1) << @intCast(x >> 7);
    const f: i32 = x & 0x7f;
    const poly: i32 = f + @as(i32, @truncate(fx.mul(fx.w(f * (128 - f)), -174) >> 16));
    if (x < 2048) return out + @as(i32, @truncate(mulWord(fx.w(poly), out) >> 7));
    return out + @as(i32, @truncate(mulWord(fx.w(poly), out >> 7)));
}

/// a * b exactly, a a word and b a two-word value (two partial products).
pub fn mulWord(a: fx.Word, b: i32) Acc {
    return (fx.mul(a, fx.w(b >> 16)) << 16) + fx.mul(a, fx.w(b & 0xffff));
}

/// silk_gains_dequant.
pub fn gainsDequant(gains_q16: []i32, ind: []const i8, prev_ind: *i8, conditional: bool) void {
    for (gains_q16, ind, 0..) |*g, v, k| {
        var p: i32 = prev_ind.*;
        if (k == 0 and !conditional) {
            p = @max(v, p - 16);
        } else {
            const tmp: i32 = @as(i32, v) - 4;
            const thresh: i32 = 2 * 36 - 64 + p;
            if (tmp > thresh) p += (tmp << 1) - thresh else p += tmp;
        }
        p = std.math.clamp(p, 0, 63);
        prev_ind.* = @intCast(p);
        // INV_SCALE_Q16 = 65536 * (86 * 128 / 6) / 63 = 1907825, OFFSET = 2 * 128 / 6 + 2048
        const lg: i32 = wide.smulwb(1907825, p) + 2090;
        g.* = log2lin(@min(lg, 3967));
    }
}

fn nlsfUnpack(ec_ix: *[max_lpc_order]usize, pred_q8: *[max_lpc_order]u8, cb: *const t.NlsfCb, cb1: usize) void {
    const sel = cb.ec_sel[cb1 * cb.order / 2 ..];
    var i: usize = 0;
    while (i < cb.order) : (i += 2) {
        const e = sel[i / 2];
        ec_ix[i] = ((e >> 1) & 7) * 9;
        pred_q8[i] = cb.pred_q8[i + (e & 1) * (cb.order - 1)];
        ec_ix[i + 1] = ((e >> 5) & 7) * 9;
        pred_q8[i + 1] = cb.pred_q8[i + ((e >> 4) & 1) * (cb.order - 1) + 1];
    }
}

/// silk_NLSF_decode: codebook vector plus the predicted residual, then stabilised.
pub fn nlsfDecode(nlsf: []i16, ind: []const i8, cb: *const t.NlsfCb) void {
    var ec_ix: [max_lpc_order]usize = undefined;
    var pred_q8: [max_lpc_order]u8 = undefined;
    const cb1: usize = @intCast(ind[0]);
    nlsfUnpack(&ec_ix, &pred_q8, cb, cb1);
    var res_q10: [max_lpc_order]i32 = undefined;
    var out_q10: i32 = 0;
    var i = cb.order;
    while (i > 0) {
        i -= 1;
        const pred: i32 = @truncate(fx.mul(fx.w(out_q10), pred_q8[i]) >> 8);
        out_q10 = @as(i32, ind[i + 1]) << 10;
        if (out_q10 > 0) out_q10 -= 102 else if (out_q10 < 0) out_q10 += 102; // 0.1 in Q10
        out_q10 = pred + @as(i32, @truncate(fx.mul(fx.w(out_q10), fx.w(cb.quant_step_size_q16)) >> 16));
        res_q10[i] = out_q10;
    }
    for (0..cb.order) |k| {
        const w = cb.cb1_wght_q9[cb1 * cb.order + k];
        const v = wide.div32(res_q10[k] << 14, w) + (@as(i32, cb.cb1_q8[cb1 * cb.order + k]) << 7);
        nlsf[k] = @intCast(std.math.clamp(v, 0, 32767));
    }
    nlsfStabilize(nlsf[0..cb.order], cb.delta_min_q15);
}

fn nlsfStabilize(nlsf: []i16, delta_min: []const i16) void {
    const l = nlsf.len;
    for (0..20) |_| {
        var min_diff: i32 = @as(i32, nlsf[0]) - delta_min[0];
        var idx: usize = 0;
        for (1..l) |i| {
            const d: i32 = @as(i32, nlsf[i]) - (@as(i32, nlsf[i - 1]) + delta_min[i]);
            if (d < min_diff) {
                min_diff = d;
                idx = i;
            }
        }
        const d_end: i32 = (1 << 15) - (@as(i32, nlsf[l - 1]) + delta_min[l]);
        if (d_end < min_diff) {
            min_diff = d_end;
            idx = l;
        }
        if (min_diff >= 0) return;
        if (idx == 0) {
            nlsf[0] = delta_min[0];
        } else if (idx == l) {
            nlsf[l - 1] = @intCast((1 << 15) - @as(i32, delta_min[l]));
        } else {
            var min_center: i32 = 0;
            for (0..idx) |k| min_center += delta_min[k];
            min_center += delta_min[idx] >> 1;
            var max_center: i32 = 1 << 15;
            var k = l;
            while (k > idx) : (k -= 1) max_center -= delta_min[k];
            max_center -= delta_min[idx] >> 1;
            const sum: i32 = @as(i32, nlsf[idx - 1]) + nlsf[idx];
            // silk_LIMIT accepts its bounds in either order
            const center = std.math.clamp(wide.rshiftRound(sum, 1), @min(min_center, max_center), @max(min_center, max_center));
            nlsf[idx - 1] = @intCast(center - (delta_min[idx] >> 1));
            nlsf[idx] = @intCast(@as(i32, nlsf[idx - 1]) + delta_min[idx]);
        }
    }
    // fall back: sort, then push apart
    std.sort.insertion(i16, nlsf, {}, std.sort.asc(i16));
    nlsf[0] = @max(nlsf[0], delta_min[0]);
    for (1..l) |i| nlsf[i] = @max(nlsf[i], @as(i16, @intCast(@min(32767, @as(i32, nlsf[i - 1]) + delta_min[i]))));
    nlsf[l - 1] = @intCast(@min(@as(i32, nlsf[l - 1]), (1 << 15) - @as(i32, delta_min[l])));
    var i = l - 1;
    while (i > 0) {
        i -= 1;
        nlsf[i] = @intCast(@min(@as(i32, nlsf[i]), @as(i32, nlsf[i + 1]) - delta_min[i + 1]));
    }
}

/// out = round(a * b / 2^16) for a 2 cos value (a word, Q16) times a polynomial coefficient.
fn polyMul(a: i32, b: i32) i32 {
    const p = mulWord(fx.w(a), b);
    return @truncate(((p >> 15) + 1) >> 1);
}

/// silk_bwexpander_32.
fn bwexpander32(ar: []i32, chirp_in: i32) void {
    var chirp = chirp_in;
    const minus_one = chirp - 65536;
    for (ar[0 .. ar.len - 1]) |*a| {
        a.* = wide.smulww(chirp, a.*);
        chirp += @truncate((fx.mul(fx.w(chirp), fx.w(minus_one)) + (1 << 15)) >> 16);
    }
    ar[ar.len - 1] = wide.smulww(chirp, ar[ar.len - 1]);
}

/// silk_LPC_fit: 32-bit coefficients in Q17 to 16-bit Q12, bandwidth-expanding until they fit.
fn lpcFit(a_q12: []i16, a: []i32) void {
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        var maxabs: i32 = 0;
        var idx: usize = 0;
        for (a, 0..) |v, k| {
            const av: i32 = @intCast(@abs(v));
            if (av > maxabs) {
                maxabs = av;
                idx = k;
            }
        }
        maxabs = wide.rshiftRound(maxabs, 5);
        if (maxabs <= 32767) break;
        maxabs = @min(maxabs, 163838);
        const num = (maxabs - 32767) << 14;
        const den = (maxabs * @as(i32, @intCast(idx + 1))) >> 2;
        const chirp = 65470 - wide.div32(num, den); // 0.999 in Q16
        bwexpander32(a, chirp);
    }
    if (i == 10) {
        for (a_q12, a) |*o, *v| {
            o.* = wide.sat16(wide.rshiftRound(v.*, 5));
            v.* = @as(i32, o.*) << 5;
        }
    } else {
        for (a_q12, a) |*o, v| o.* = @intCast(wide.rshiftRound(v, 5));
    }
}

/// silk_LPC_inverse_pred_gain: false when the filter is unstable or its gain too high.
fn lpcStable(a_q12: []const i16) bool {
    const qa = 24;
    const a_limit: i32 = 16773022; // 0.99975 in Q24
    var a: [max_lpc_order]i32 = undefined;
    var dc: i32 = 0;
    for (a_q12, 0..) |v, k| {
        dc += v;
        a[k] = @as(i32, v) << (qa - 12);
    }
    if (dc >= 4096) return false;
    var inv_gain: i32 = 1 << 30;
    var k = a_q12.len - 1;
    while (k > 0) : (k -= 1) {
        if (a[k] > a_limit or a[k] < -a_limit) return false;
        const rc: i32 = -(a[k] << (31 - qa));
        const rc_mult1: i32 = (1 << 30) - wide.smmul(rc, rc);
        inv_gain = wide.smmul(inv_gain, rc_mult1) << 2;
        if (inv_gain < 107374) return false; // 1 / 1e4 in Q30
        const mult2q: u6 = @intCast(32 - @clz(@as(u32, @intCast(@abs(rc_mult1)))));
        const rc_mult2 = wide.inverse32VarQ(rc_mult1, @as(i32, mult2q) + 30);
        for (0..(k + 1) >> 1) |n| {
            const t1 = a[n];
            const t2 = a[k - n - 1];
            const v1 = roundVar(wide.subSat32(t1, @truncate(wide.mulRound(t2, rc, 31))), rc_mult2, mult2q) orelse return false;
            const v2 = roundVar(wide.subSat32(t2, @truncate(wide.mulRound(t1, rc, 31))), rc_mult2, mult2q) orelse return false;
            a[n] = v1;
            a[k - n - 1] = v2;
        }
    }
    if (a[0] > a_limit or a[0] < -a_limit) return false;
    const rc: i32 = -(a[0] << (31 - qa));
    const rc_mult1: i32 = (1 << 30) - wide.smmul(rc, rc);
    inv_gain = wide.smmul(inv_gain, rc_mult1) << 2;
    return inv_gain >= 107374;
}

/// RSHIFT_ROUND64(a * b, s) when it fits 32 bits, else null.
fn roundVar(a: i32, b: i32, s: u6) ?i32 {
    const lo: Acc = std.math.minInt(i32);
    const hi: Acc = std.math.maxInt(i32);
    var v: Acc = undefined;
    if (s >= 17) {
        v = wide.mulRoundVar(a, b, s);
    } else {
        // s == 16: floor(a b / 2^15), which only overflows when the result is far out of range
        const fl = wide.mulFloor(a, b, 16);
        if (fl > hi or fl < lo) return null;
        v = (mulFloor15(a, b) + 1) >> 1;
    }
    if (v > hi or v < lo) return null;
    return @intCast(v);
}

/// floor(a b / 2^15) when floor(a b / 2^16) fits 32 bits.
fn mulFloor15(a: i32, b: i32) Acc {
    const ah: i32 = a >> 16;
    const al: i32 = a & 0xffff;
    const bh: i32 = b >> 16;
    const bl: i32 = b & 0xffff;
    const p2 = fx.mul(fx.w(ah), fx.w(bh));
    const p1 = fx.mul(fx.w(ah), fx.w(bl)) + fx.mul(fx.w(al), fx.w(bh));
    const p0 = fx.mul(fx.w(al), fx.w(bl));
    return (p2 << 17) + (p1 << 1) + (p0 >> 15);
}

/// silk_NLSF2A: NLSFs (Q15) to monic LPC coefficients in Q12, stable.
pub fn nlsf2a(a_q12: []i16, nlsf: []const i16) void {
    const ordering16 = [16]u8{ 0, 15, 8, 7, 4, 11, 12, 3, 2, 13, 10, 5, 6, 9, 14, 1 };
    const ordering10 = [10]u8{ 0, 9, 6, 3, 4, 5, 8, 1, 2, 7 };
    const d = nlsf.len;
    const ordering: []const u8 = if (d == 16) &ordering16 else &ordering10;
    var cos_qa: [max_lpc_order]i32 = undefined;
    for (0..d) |k| {
        const f_int: usize = @intCast(nlsf[k] >> 8);
        const f_frac: i32 = nlsf[k] - (@as(i32, @intCast(f_int)) << 8);
        const cos_val: i32 = t.lsf_cos_q12[f_int];
        const delta: i32 = t.lsf_cos_q12[f_int + 1] - cos_val;
        cos_qa[ordering[k]] = wide.rshiftRound((cos_val << 8) + delta * f_frac, 4);
    }
    const dd = d >> 1;
    var p: [max_lpc_order / 2 + 1]i32 = undefined;
    var q: [max_lpc_order / 2 + 1]i32 = undefined;
    findPolyStrided(&p, &cos_qa, 0, dd);
    findPolyStrided(&q, &cos_qa, 1, dd);
    var a32: [max_lpc_order]i32 = undefined;
    for (0..dd) |k| {
        const pt = p[k + 1] + p[k];
        const qt = q[k + 1] - q[k];
        a32[k] = -qt - pt;
        a32[d - k - 1] = qt - pt;
    }
    lpcFit(a_q12[0..d], a32[0..d]);
    var i: u5 = 0;
    while (!lpcStable(a_q12[0..d]) and i < 16) : (i += 1) {
        bwexpander32(a32[0..d], 65536 - (@as(i32, 2) << i));
        for (0..d) |k| a_q12[k] = @intCast(wide.rshiftRound(a32[k], 5));
    }
}

/// find_poly over every other entry of c from `off` (libopus passes &cLSF[0] and &cLSF[1]).
fn findPolyStrided(out: []i32, c: []const i32, off: usize, dd: usize) void {
    out[0] = 1 << 16;
    out[1] = -c[off];
    for (1..dd) |k| {
        const f = c[off + 2 * k];
        out[k + 1] = (out[k - 1] << 1) - polyMul(f, out[k]);
        var n = k;
        while (n > 1) : (n -= 1) out[n] += out[n - 2] - polyMul(f, out[n - 1]);
        out[1] -= f;
    }
}

/// silk_decode_pitch: per-subframe lags from the lag index and contour.
pub fn decodePitch(lag_index: i16, contour: i8, lags: []i32, fs_khz: u8, nb_subfr: usize) void {
    const cb: []const i8, const size: usize = if (fs_khz == 8)
        (if (nb_subfr == 4) .{ &t.cb_lags_stage2, 11 } else .{ &t.cb_lags_stage2_10ms, 3 })
    else
        (if (nb_subfr == 4) .{ &t.cb_lags_stage3, 34 } else .{ &t.cb_lags_stage3_10ms, 12 });
    const min_lag: i32 = 2 * @as(i32, fs_khz);
    const max_lag: i32 = 18 * @as(i32, fs_khz);
    const lag: i32 = min_lag + lag_index;
    for (0..nb_subfr) |k| {
        lags[k] = std.math.clamp(lag + cb[k * size + @as(usize, @intCast(contour))], min_lag, max_lag);
    }
}

/// The decoded frame parameters (silk_decoder_control).
pub const Control = struct {
    pitch_l: [max_nb_subfr]i32 = @splat(0),
    gains_q16: [max_nb_subfr]i32 = @splat(0),
    pred_coef_q12: [2][max_lpc_order]i16 = @splat(@splat(0)),
    ltp_coef_q14: [ltp_order * max_nb_subfr]i16 = @splat(0),
    ltp_scale_q14: i32 = 0,
};

/// silk_decode_parameters.
pub fn decodeParameters(st: *State, ix: *Indices, ctl: *Control, cond: CondCoding) void {
    const n = st.nb_subfr;
    const d = st.lpc_order;
    gainsDequant(ctl.gains_q16[0..n], ix.gains[0..n], &st.last_gain_index, cond == .conditionally);
    var nlsf: [max_lpc_order]i16 = undefined;
    nlsfDecode(nlsf[0..d], &ix.nlsf, st.cb);
    nlsf2a(ctl.pred_coef_q12[1][0..d], nlsf[0..d]);
    if (st.first_frame_after_reset) ix.nlsf_interp_q2 = 4;
    if (ix.nlsf_interp_q2 < 4) {
        var nlsf0: [max_lpc_order]i16 = undefined;
        for (0..d) |i| {
            const diff: i32 = @as(i32, nlsf[i]) - st.prev_nlsf_q15[i];
            nlsf0[i] = @intCast(st.prev_nlsf_q15[i] + ((ix.nlsf_interp_q2 * diff) >> 2));
        }
        nlsf2a(ctl.pred_coef_q12[0][0..d], nlsf0[0..d]);
    } else {
        ctl.pred_coef_q12[0] = ctl.pred_coef_q12[1];
    }
    @memcpy(st.prev_nlsf_q15[0..d], nlsf[0..d]);
    if (ix.signal_type == .voiced) {
        decodePitch(ix.lag, ix.contour, ctl.pitch_l[0..n], st.fs_khz, n);
        const cbk = t.ltp_vq_q7[ix.per_index];
        for (0..n) |k| {
            const row: usize = @intCast(ix.ltp[k]);
            for (0..ltp_order) |i| ctl.ltp_coef_q14[k * ltp_order + i] = @as(i16, cbk[row * ltp_order + i]) << 7;
        }
        ctl.ltp_scale_q14 = t.ltp_scales_q14[ix.ltp_scale_index];
    } else {
        @memset(ctl.pitch_l[0..n], 0);
        @memset(ctl.ltp_coef_q14[0 .. ltp_order * n], 0);
        ix.per_index = 0;
        ctl.ltp_scale_q14 = 0;
    }
}

test "log2lin matches its endpoints" {
    try std.testing.expectEqual(@as(i32, 1), log2lin(0));
    try std.testing.expectEqual(@as(i32, 1 << 16), log2lin(16 * 128));
}
