//! PVQ codeword decoding (RFC 6716 §4.3.4.2), after libopus celt/cwrs.c cwrsi with the
//! CELT_PVQ_U table: an index in [0, V(N, K)) back to a vector of N integers whose magnitudes
//! sum to K. Exact 32-bit unsigned compares and subtractions against the table.
const std = @import("std");
const t = @import("tables.zig");
const range = @import("../range.zig");
const fx = @import("../fx.zig");

fn row(n: usize, k: usize) u32 {
    return fx.lut(u32, &t.pvq_u_data, t.pvq_u_row[n] + k);
}

/// Fills y with the pulses; returns sum y^2 (fits a word: K <= 128 per band split).
pub fn decode(y: []i32, k_in: usize, dec: *range.Decoder) fx.Acc {
    const n_in = y.len;
    var i = dec.uint(t.pvqV(n_in, k_in));
    var n = n_in;
    var k = k_in;
    var yy: fx.Acc = 0;
    var idx: usize = 0;
    while (n > 2) : (n -= 1) {
        var val: i32 = undefined;
        if (k >= n) {
            var p = row(n, k + 1);
            const neg = i >= p;
            if (neg) i -= p;
            const k0 = k;
            const q = row(n, n);
            if (q > i) {
                k = n;
                while (true) {
                    k -= 1;
                    p = row(k, n);
                    if (p <= i) break;
                }
            } else {
                p = row(n, k);
                while (p > i) {
                    k -= 1;
                    p = row(n, k);
                }
            }
            i -= p;
            val = @intCast(k0 - k);
            if (neg) val = -val;
        } else {
            var p = row(k, n);
            const q = row(k + 1, n);
            if (p <= i and i < q) {
                i -= p;
                val = 0;
            } else {
                const neg = i >= q;
                if (neg) i -= q;
                const k0 = k;
                while (true) {
                    k -= 1;
                    p = row(k, n);
                    if (p <= i) break;
                }
                i -= p;
                val = @intCast(k0 - k);
                if (neg) val = -val;
            }
        }
        y[idx] = val;
        idx += 1;
        yy += val * val;
    }
    // n == 2
    const p: u32 = @intCast(2 * k + 1);
    const neg = i >= p;
    if (neg) i -= p;
    const k0 = k;
    k = (i + 1) >> 1;
    if (k != 0) i -= @intCast(2 * k - 1);
    var val: i32 = @intCast(k0 - k);
    if (neg) val = -val;
    y[idx] = val;
    yy += val * val;
    // n == 1
    val = @intCast(k);
    if (i != 0) val = -val;
    y[idx + 1] = val;
    yy += val * val;
    return yy;
}
