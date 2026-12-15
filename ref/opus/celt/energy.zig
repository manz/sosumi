//! Band energies (RFC 6716 §4.3.2), after libopus celt/quant_bands.c: coarse energy with its
//! time and frequency prediction, then the fine and the final bits. Log energies are Q10
//! (DB_SHIFT 10) in a word, the predictor state Q17: |28 * 2^17| < 2^22, so all of it is
//! 24-bit native.
const std = @import("std");
const t = @import("tables.zig");
const range = @import("../range.zig");
const fx = @import("../fx.zig");
const rate = @import("rate.zig");

const Word = fx.Word;
const Acc = fx.Acc;
const db_shift = 10;
const nb = t.nb_ebands;

/// Per channel, nb_ebands log energies in Q10 (oldEBands, 2 x 21 words).
pub const Bands = [2 * nb]Word;

pub fn unquantCoarse(start: usize, end: usize, old: *Bands, intra: bool, dec: *range.Decoder, c: u2, lm: u2) void {
    const prob = &t.e_prob_model[lm][@intFromBool(intra)];
    var prev = [2]Acc{ 0, 0 };
    const coef: Word = if (intra) 0 else fx.w(t.pred_coef[lm]);
    const beta: Word = if (intra) fx.w(t.beta_intra) else fx.w(t.beta_coef[lm]);
    const budget: i32 = @intCast(dec.storage * 8);
    for (start..end) |i| {
        for (0..c) |ch| {
            const tell = dec.tell();
            var qi: i32 = undefined;
            if (budget - tell >= 15) {
                const pi: usize = 2 * @as(usize, @min(i, 20));
                qi = dec.laplace(@as(u32, prob[pi]) << 7, @as(u32, prob[pi + 1]) << 6);
            } else if (budget - tell >= 2) {
                const s: i32 = @intCast(dec.icdf(&t.small_energy_icdf, 2));
                qi = (s >> 1) ^ -(s & 1);
            } else if (budget - tell >= 1) {
                qi = -@as(i32, @intFromBool(dec.bitLogp(1)));
            } else qi = -1;
            const q: Acc = @as(Acc, qi) << db_shift;
            const e = &old[i + ch * nb];
            e.* = @max(-9 << db_shift, e.*);
            var tmp: Acc = fx.pshr(fx.mul(coef, e.*), 8) + prev[ch] + (q << 7);
            tmp = @max(-28 << (db_shift + 7), tmp);
            e.* = fx.w(fx.pshr(tmp, 7));
            prev[ch] = prev[ch] + (q << 7) - fx.mul(beta, fx.w(fx.pshr(q, 8)));
        }
    }
}

pub fn unquantFine(start: usize, end: usize, old: *Bands, fine_quant: *const [nb]i32, dec: *range.Decoder, c: u2) void {
    for (start..end) |i| {
        const fq = fine_quant[i];
        if (fq <= 0) continue;
        for (0..c) |ch| {
            const q2: i32 = @intCast(dec.bits(@intCast(fq)));
            const offset: i32 = (((q2 << db_shift) + (1 << (db_shift - 1))) >> @intCast(fq)) - (1 << (db_shift - 1));
            old[i + ch * nb] += fx.w(offset);
        }
    }
}

pub fn unquantFinalise(start: usize, end: usize, old: *Bands, fine_quant: *const [nb]i32, fine_priority: *const [nb]i32, bits_left_in: i32, dec: *range.Decoder, c: u2) void {
    var bits_left = bits_left_in;
    for (0..2) |prio| {
        var i = start;
        while (i < end and bits_left >= c) : (i += 1) {
            if (fine_quant[i] >= rate.max_fine_bits or fine_priority[i] != prio) continue;
            for (0..c) |ch| {
                const q2: i32 = @intCast(dec.bits(1));
                const offset: i32 = ((q2 << db_shift) - (1 << (db_shift - 1))) >> @intCast(fine_quant[i] + 1);
                old[i + ch * nb] += fx.w(offset);
                bits_left -= 1;
            }
        }
    }
}
