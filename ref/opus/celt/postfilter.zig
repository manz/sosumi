//! The pitch post-filter (RFC 6716 §4.3.7.1), after libopus celt/celt.c comb_filter: a
//! three-tap comb at the pitch period, cross-faded with the window over the overlap when its
//! parameters change. Runs in place, so the decoder's filter is recursive, as in libopus.
//! Signal words (Q6), Q15 gains; each output is one 48-bit sum of up to eleven products,
//! rounded once (a tap pair is two products: the pair's sum can pass 2^23). It reads up to
//! period + 2 = 1026 samples back.
const std = @import("std");
const t = @import("tables.zig");
const fx = @import("../fx.zig");
const mdct = @import("mdct.zig");

const Word = fx.Word;
const Acc = fx.Acc;
pub const min_period = 15;
pub const max_period = 1024;

/// In place over buf[at .. at + n], reading buf[at - T - 2 ..].
pub fn comb(buf: []Word, at: usize, t0_in: i32, t1_in: i32, n: usize, g0: Word, g1: Word, tapset0: usize, tapset1: usize, overlap_in: usize) void {
    if (g0 == 0 and g1 == 0) return;
    const t0: usize = @intCast(@max(t0_in, min_period));
    const t1: usize = @intCast(@max(t1_in, min_period));
    const g = t.comb_gains;
    const g00 = fx.mulP15(g0, fx.w(g[tapset0][0]));
    const g01 = fx.mulP15(g0, fx.w(g[tapset0][1]));
    const g02 = fx.mulP15(g0, fx.w(g[tapset0][2]));
    const g10 = fx.mulP15(g1, fx.w(g[tapset1][0]));
    const g11 = fx.mulP15(g1, fx.w(g[tapset1][1]));
    const g12 = fx.mulP15(g1, fx.w(g[tapset1][2]));
    var overlap = overlap_in;
    if (g0 == g1 and t0 == t1 and tapset0 == tapset1) overlap = 0;
    // in place, as libopus runs it: the taps read outputs already written, so the decoder's
    // filter is recursive (a comb on y[n - T])
    var i: usize = 0;
    while (i < overlap) : (i += 1) {
        const x = at + i;
        // f = window^2, Q15
        const f: Word = fx.w(fx.mul(mdct.window[i], mdct.window[i]) >> 31);
        const nf: Word = 32767 - f;
        var acc: Acc = @as(Acc, buf[x]) << 15;
        acc += fx.mul(fx.mulQ15(nf, g00), buf[x - t0]);
        acc += fx.mul(fx.mulQ15(nf, g01), buf[x - t0 + 1]) + fx.mul(fx.mulQ15(nf, g01), buf[x - t0 - 1]);
        acc += fx.mul(fx.mulQ15(nf, g02), buf[x - t0 + 2]) + fx.mul(fx.mulQ15(nf, g02), buf[x - t0 - 2]);
        acc += fx.mul(fx.mulQ15(f, g10), buf[x - t1]);
        acc += fx.mul(fx.mulQ15(f, g11), buf[x - t1 + 1]) + fx.mul(fx.mulQ15(f, g11), buf[x - t1 - 1]);
        acc += fx.mul(fx.mulQ15(f, g12), buf[x - t1 + 2]) + fx.mul(fx.mulQ15(f, g12), buf[x - t1 - 2]);
        buf[x] = fx.w(fx.satTo(fx.pshr(acc, 15), mdct.sig_sat));
    }
    if (g1 == 0) return;
    while (i < n) : (i += 1) {
        const x = at + i;
        var acc: Acc = @as(Acc, buf[x]) << 15;
        acc += fx.mul(g10, buf[x - t1]);
        acc += fx.mul(g11, buf[x - t1 + 1]) + fx.mul(g11, buf[x - t1 - 1]);
        acc += fx.mul(g12, buf[x - t1 + 2]) + fx.mul(g12, buf[x - t1 - 2]);
        buf[x] = fx.w(fx.satTo(fx.pshr(acc, 15), mdct.sig_sat));
    }
}
