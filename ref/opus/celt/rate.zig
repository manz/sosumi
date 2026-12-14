//! CELT's bit allocation (RFC 6716 §4.3.3), after libopus celt/rate.c, celt/rate.h and
//! init_caps (celt/celt.c). Integer bookkeeping in 1/8 bits; it decides how many symbols the
//! range decoder reads, so it is exact. Its divisions (by band widths in coefficients, by the
//! fine-energy denominator) go through range.udiv.
const std = @import("std");
const t = @import("tables.zig");
const range = @import("../range.zig");

const bitres = range.bitres;
pub const max_fine_bits = 8;
const fine_offset = 21;
const alloc_steps = 6;
const log2_frac_table = [24]u8{ 0, 8, 13, 16, 19, 21, 23, 24, 26, 27, 28, 29, 30, 31, 32, 32, 33, 34, 34, 35, 36, 36, 37, 37 };

fn udiv(n: i32, d: i32) i32 {
    return @intCast(range.udiv(@intCast(n), @intCast(d)));
}

/// Signed division truncating toward zero (celt_sudiv).
pub fn sudiv(n: i32, d: i32) i32 {
    return if (n < 0) -udiv(-n, d) else udiv(n, d);
}

pub fn width(i: usize) i32 {
    return t.ebands[i + 1] - t.ebands[i];
}

pub fn initCaps(cap: *[t.nb_ebands]i32, lm: u2, c: u2) void {
    for (0..t.nb_ebands) |i| {
        const n = width(i) << lm;
        cap[i] = (@as(i32, t.cache_caps[t.nb_ebands * (2 * @as(usize, lm) + c - 1) + i]) + 64) * c * n >> 2;
    }
}

pub fn getPulses(i: i32) i32 {
    return if (i < 8) i else (8 + (i & 7)) << @intCast((i >> 3) - 1);
}

fn cache(band: usize, lm: i32) []const u8 {
    const idx = t.cache_index[@as(usize, @intCast(lm + 1)) * t.nb_ebands + band];
    return t.cache_bits[@intCast(idx)..];
}

pub fn bits2pulses(band: usize, lm: i32, bits_in: i32) i32 {
    const c = cache(band, lm);
    var lo: i32 = 0;
    var hi: i32 = c[0];
    const bits = bits_in - 1;
    for (0..6) |_| {
        const mid = (lo + hi + 1) >> 1;
        if (@as(i32, c[@intCast(mid)]) >= bits) hi = mid else lo = mid;
    }
    const lo_bits: i32 = if (lo == 0) -1 else c[@intCast(lo)];
    return if (bits - lo_bits <= @as(i32, c[@intCast(hi)]) - bits) lo else hi;
}

pub fn pulses2bits(band: usize, lm: i32, pulses: i32) i32 {
    if (pulses == 0) return 0;
    return @as(i32, cache(band, lm)[@intCast(pulses)]) + 1;
}

/// clt_compute_allocation's results.
pub const Allocation = struct {
    pulses: [t.nb_ebands]i32 = @splat(0),
    fine_quant: [t.nb_ebands]i32 = @splat(0),
    fine_priority: [t.nb_ebands]i32 = @splat(0),
    intensity: i32 = 0,
    dual_stereo: bool = false,
    balance: i32 = 0,
    coded_bands: i32 = 0,
};

pub fn compute(
    start: usize,
    end: usize,
    offsets: *const [t.nb_ebands]i32,
    cap: *const [t.nb_ebands]i32,
    alloc_trim: i32,
    total_in: i32,
    c: u2,
    lm: u2,
    dec: *range.Decoder,
) Allocation {
    var a: Allocation = .{};
    const cc: i32 = c;
    var total: i32 = @max(total_in, 0);
    const len = t.nb_ebands;
    var skip_start = start;
    const skip_rsv: i32 = if (total >= 1 << bitres) 1 << bitres else 0;
    total -= skip_rsv;
    var intensity_rsv: i32 = 0;
    var dual_stereo_rsv: i32 = 0;
    if (c == 2) {
        intensity_rsv = log2_frac_table[end - start];
        if (intensity_rsv > total) {
            intensity_rsv = 0;
        } else {
            total -= intensity_rsv;
            dual_stereo_rsv = if (total >= 1 << bitres) 1 << bitres else 0;
            total -= dual_stereo_rsv;
        }
    }
    var bits1: [len]i32 = @splat(0);
    var bits2: [len]i32 = @splat(0);
    var thresh: [len]i32 = @splat(0);
    var trim_offset: [len]i32 = @splat(0);
    for (start..end) |j| {
        thresh[j] = @max(cc << bitres, (3 * width(j) << lm << bitres) >> 4);
        trim_offset[j] = cc * width(j) * (alloc_trim - 5 - lm) * @as(i32, @intCast(end - j - 1)) * (@as(i32, 1) << (@as(u5, lm) + bitres)) >> 6;
        if (width(j) << lm == 1) trim_offset[j] -= cc << bitres;
    }
    var lo: i32 = 1;
    var hi: i32 = t.nb_alloc_vectors - 1;
    while (lo <= hi) {
        var done = false;
        var psum: i32 = 0;
        const mid = (lo + hi) >> 1;
        var j = end;
        while (j > start) {
            j -= 1;
            var bitsj = cc * width(j) * @as(i32, t.band_allocation[@as(usize, @intCast(mid)) * len + j]) << lm >> 2;
            if (bitsj > 0) bitsj = @max(0, bitsj + trim_offset[j]);
            bitsj += offsets[j];
            if (bitsj >= thresh[j] or done) {
                done = true;
                psum += @min(bitsj, cap[j]);
            } else if (bitsj >= cc << bitres) {
                psum += cc << bitres;
            }
        }
        if (psum > total) hi = mid - 1 else lo = mid + 1;
    }
    hi = lo;
    lo -= 1;
    for (start..end) |j| {
        var bits1j = cc * width(j) * @as(i32, t.band_allocation[@as(usize, @intCast(lo)) * len + j]) << lm >> 2;
        var bits2j = if (hi >= t.nb_alloc_vectors) cap[j] else cc * width(j) * @as(i32, t.band_allocation[@as(usize, @intCast(hi)) * len + j]) << lm >> 2;
        if (bits1j > 0) bits1j = @max(0, bits1j + trim_offset[j]);
        if (bits2j > 0) bits2j = @max(0, bits2j + trim_offset[j]);
        if (lo > 0) bits1j += offsets[j];
        bits2j += offsets[j];
        if (offsets[j] > 0) skip_start = j;
        bits2j = @max(0, bits2j - bits1j);
        bits1[j] = bits1j;
        bits2[j] = bits2j;
    }
    interp(&a, start, end, skip_start, &bits1, &bits2, &thresh, cap, total, skip_rsv, intensity_rsv, dual_stereo_rsv, c, lm, dec);
    return a;
}

fn interp(
    a: *Allocation,
    start: usize,
    end: usize,
    skip_start: usize,
    bits1: *const [t.nb_ebands]i32,
    bits2: *const [t.nb_ebands]i32,
    thresh: *const [t.nb_ebands]i32,
    cap: *const [t.nb_ebands]i32,
    total_in: i32,
    skip_rsv: i32,
    intensity_rsv_in: i32,
    dual_stereo_rsv_in: i32,
    c: u2,
    lm: u2,
    dec: *range.Decoder,
) void {
    const cc: i32 = c;
    var total = total_in;
    var intensity_rsv = intensity_rsv_in;
    var dual_stereo_rsv = dual_stereo_rsv_in;
    const alloc_floor: i32 = cc << bitres;
    const stereo: u5 = if (c > 1) 1 else 0;
    const log_m: i32 = @as(i32, lm) << bitres;
    var lo: i32 = 0;
    var hi: i32 = 1 << alloc_steps;
    const bits = &a.pulses;
    const ebits = &a.fine_quant;
    const fine_priority = &a.fine_priority;
    for (0..alloc_steps) |_| {
        const mid = (lo + hi) >> 1;
        var psum: i32 = 0;
        var done = false;
        var j = end;
        while (j > start) {
            j -= 1;
            const tmp = bits1[j] + (mid * bits2[j] >> alloc_steps);
            if (tmp >= thresh[j] or done) {
                done = true;
                psum += @min(tmp, cap[j]);
            } else if (tmp >= alloc_floor) {
                psum += alloc_floor;
            }
        }
        if (psum > total) hi = mid else lo = mid;
    }
    var psum: i32 = 0;
    var done = false;
    {
        var j = end;
        while (j > start) {
            j -= 1;
            var tmp = bits1[j] + (lo * bits2[j] >> alloc_steps);
            if (tmp < thresh[j] and !done) {
                tmp = if (tmp >= alloc_floor) alloc_floor else 0;
            } else done = true;
            tmp = @min(tmp, cap[j]);
            bits[j] = tmp;
            psum += tmp;
        }
    }
    const eb = t.ebands;
    var coded_bands: usize = end;
    while (true) : (coded_bands -= 1) {
        const j = coded_bands - 1;
        if (j <= skip_start) {
            total += skip_rsv;
            break;
        }
        var left = total - psum;
        const span: i32 = eb[coded_bands] - eb[start];
        const percoeff = udiv(left, span);
        left -= span * percoeff;
        const rem: i32 = @max(left - (eb[j] - eb[start]), 0);
        const band_width: i32 = eb[coded_bands] - eb[j];
        var band_bits = bits[j] + percoeff * band_width + rem;
        if (band_bits >= @max(thresh[j], alloc_floor + (1 << bitres))) {
            if (dec.bitLogp(1)) break;
            psum += 1 << bitres;
            band_bits -= 1 << bitres;
        }
        psum -= bits[j] + intensity_rsv;
        if (intensity_rsv > 0) intensity_rsv = log2_frac_table[j - start];
        psum += intensity_rsv;
        if (band_bits >= alloc_floor) {
            psum += alloc_floor;
            bits[j] = alloc_floor;
        } else {
            bits[j] = 0;
        }
    }
    std.debug.assert(coded_bands > start);
    if (intensity_rsv > 0) {
        a.intensity = @as(i32, @intCast(start)) + @as(i32, @intCast(dec.uint(@intCast(coded_bands + 1 - start))));
    } else a.intensity = 0;
    if (a.intensity <= start) {
        total += dual_stereo_rsv;
        dual_stereo_rsv = 0;
    }
    a.dual_stereo = if (dual_stereo_rsv > 0) dec.bitLogp(1) else false;
    var left = total - psum;
    const span: i32 = eb[coded_bands] - eb[start];
    const percoeff = udiv(left, span);
    left -= span * percoeff;
    for (start..coded_bands) |j| bits[j] += percoeff * width(j);
    for (start..coded_bands) |j| {
        const tmp: i32 = @min(left, width(j));
        bits[j] += tmp;
        left -= tmp;
    }
    var balance: i32 = 0;
    var j: usize = start;
    while (j < coded_bands) : (j += 1) {
        const n: i32 = width(j) << lm;
        const bit = bits[j] + balance;
        var excess: i32 = undefined;
        if (n > 1) {
            excess = @max(bit - cap[j], 0);
            bits[j] = bit - excess;
            const den: i32 = cc * n + @intFromBool(c == 2 and n > 2 and !a.dual_stereo and j < a.intensity);
            const nclogn = den * (t.log_n[j] + log_m);
            var offset = (nclogn >> 1) - den * fine_offset;
            if (n == 2) offset += den << bitres >> 2;
            if (bits[j] + offset < den * 2 << bitres) {
                offset += nclogn >> 2;
            } else if (bits[j] + offset < den * 3 << bitres) {
                offset += nclogn >> 3;
            }
            ebits[j] = @max(0, bits[j] + offset + (den << (bitres - 1)));
            ebits[j] = udiv(ebits[j], den) >> bitres;
            if (cc * ebits[j] > bits[j] >> bitres) ebits[j] = bits[j] >> stereo >> bitres;
            ebits[j] = @min(ebits[j], max_fine_bits);
            fine_priority[j] = @intFromBool(ebits[j] * (den << bitres) >= bits[j] + offset);
            bits[j] -= cc * ebits[j] << bitres;
        } else {
            excess = @max(0, bit - (cc << bitres));
            bits[j] = bit - excess;
            ebits[j] = 0;
            fine_priority[j] = 1;
        }
        if (excess > 0) {
            const extra_fine: i32 = @min(excess >> (stereo + bitres), max_fine_bits - ebits[j]);
            ebits[j] += extra_fine;
            const extra_bits = extra_fine * cc << bitres;
            fine_priority[j] = @intFromBool(extra_bits >= excess - balance);
            excess -= extra_bits;
        }
        balance = excess;
    }
    a.balance = balance;
    while (j < end) : (j += 1) {
        ebits[j] = bits[j] >> stereo >> bitres;
        bits[j] = 0;
        fine_priority[j] = @intFromBool(ebits[j] < 1);
    }
    a.coded_bands = @intCast(coded_bands);
}

test "caps for a 20 ms mono frame" {
    var cap: [t.nb_ebands]i32 = undefined;
    initCaps(&cap, 3, 1);
    // band 0: (cache_caps[6 * 21] + 64) * 1 * 8 >> 2
    try std.testing.expectEqual((@as(i32, t.cache_caps[6 * 21]) + 64) * 8 >> 2, cap[0]);
    try std.testing.expectEqual(@as(i32, 3), getPulses(3));
    try std.testing.expectEqual(@as(i32, 10 << 1), getPulses(18));
}
