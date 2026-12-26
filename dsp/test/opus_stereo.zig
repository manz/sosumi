//! Stereo CELT on sm1 against the oracle (ref/opus/celt/decoder.zig `decode`, two coded and two
//! output channels; RFC 6716 4.3), stage by stage: the oracle's frame restated with a snapshot
//! after each stage, sm1's stage libraries run on the state before and compared with it. The
//! frames are the stereo fixtures' (celt_st*.pkts), each with the oracle's state before it.
const std = @import("std");
const opus = @import("opus");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../opus_player.zig");
const pk = @import("opus_pkts.zig");
const twin = @import("opus_twin.zig");
const report = @import("stats.zig").report;

const range = opus.range;
const fx = opus.fx;
const t = opus.celt.tables;
const rate = opus.celt.rate;
const energy = opus.celt.energy;
const vq = opus.celt.vq;
const bands = opus.celt.bands;
const Celt = opus.celt.decoder.Decoder;
const Word = fx.Word;
const nb = t.nb_ebands;
const bitres = range.bitres;
const testing = std.testing;

/// One stereo frame and the oracle's CELT state just before it.
pub const Frame = struct { pkt: []const u8, before: Celt, n: usize, lm: u2, c: u2 };

/// The stages' results, `rd_*` the range decoder after each.
pub const Snap = struct {
    silence: bool = false,
    transient: bool = false,
    old_coarse: energy.Bands = undefined,
    rd_coarse: range.Decoder = undefined,
    tf_res: [nb]i32 = @splat(0),
    spread: u32 = 0,
    cap: [nb]i32 = undefined,
    offsets: [nb]i32 = @splat(0),
    alloc_trim: i32 = 0,
    alloc_bits: i32 = 0,
    anti_collapse_rsv: i32 = 0,
    rd_trim: range.Decoder = undefined,
    alloc: rate.Allocation = .{},
    rd_alloc: range.Decoder = undefined,
    old_fine: energy.Bands = undefined,
    rd_fine: range.Decoder = undefined,
    x: [2 * 960]Word = @splat(0),
    masks: [2 * nb]u8 = @splat(0),
    seed: u32 = 0,
    rd_bands: range.Decoder = undefined,
};

/// The oracle's `decode` to the fine energies for one frame of `c` coded channels.
pub fn frame(self: *Celt, dec: *range.Decoder, len: usize, n: usize, c: u2, s: *Snap) void {
    var lm: u2 = 0;
    while ((@as(usize, t.short_mdct_size) << lm) != n) lm += 1;
    const start = self.start;
    const end = self.end;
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
    if (start == 0 and tell + 16 <= total_bits0) {
        if (dec.bitLogp(1)) {
            const octave: u5 = @intCast(dec.uint(6));
            _ = dec.bits(4 + octave);
            _ = dec.bits(3);
            if (dec.tell() + 2 <= total_bits0) _ = dec.icdf(&t.tapset_icdf, 2);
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
    s.silence = silence;
    s.transient = transient;
    s.old_coarse = old.*;
    s.rd_coarse = dec.*;

    twinTf(start, end, transient, &s.tf_res, lm, dec);
    tell = dec.tell();
    var spread: u32 = vq.spread_normal;
    if (tell + 4 <= total_bits0) spread = dec.icdf(&t.spread_icdf, 5);
    s.spread = spread;
    rate.initCaps(&s.cap, lm, c);
    var dynalloc_logp: u5 = 6;
    var total_bits: i32 = total_bits0 << bitres;
    var tellf: i32 = @intCast(dec.tellFrac());
    for (start..end) |i| {
        const width: i32 = @as(i32, c) * rate.width(i) << lm;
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
    s.alloc = rate.compute(start, end, &s.offsets, &s.cap, s.alloc_trim, bits, c, lm, dec);
    s.rd_alloc = dec.*;
    energy.unquantFine(start, end, old, &s.alloc.fine_quant, dec, c);
    s.old_fine = old.*;
    s.rd_fine = dec.*;
    s.seed = self.rng;
    bands.quantAll(.{
        .start = start,
        .end = end,
        .x = s.x[0..n],
        .y = if (c == 2) s.x[n .. 2 * n] else null,
        .collapse_masks = s.masks[0 .. @as(usize, c) * nb],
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
    }, dec, &s.seed);
    s.rd_bands = dec.*;
}

/// opus_twin.zig's tf_decode (libopus celt_decoder.c), which takes no channel count.
fn twinTf(start: usize, end: usize, transient: bool, tf_res: *[nb]i32, lm: u2, dec: *range.Decoder) void {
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

/// The stereo fixtures' one-frame CELT packets, each with the oracle's state before it, from a
/// run of the whole oracle decoder to two channels (caller frees).
pub fn allFrames(gpa: std.mem.Allocator) ![]Frame {
    var list: std.ArrayList(Frame) = .empty;
    errdefer list.deinit(gpa);
    const dec = try gpa.create(opus.decoder.Decoder);
    defer gpa.destroy(dec);
    var pcm: [opus.decoder.max_frame * 2]i16 = undefined;
    inline for (.{ "celt_st24.pkts", "celt_st64.pkts", "celt_st128.pkts", "celt_stsm.pkts", "celt_stpan.pkts" }) |file| {
        const pkts = try pk.split(gpa, @embedFile(file));
        defer gpa.free(pkts);
        dec.* = opus.decoder.Decoder.init(2);
        for (pkts) |p| {
            const toc = opus.packet.Toc.parse(p[0]);
            if (toc.mode == .celt and p[0] & 3 == 0) {
                var before = dec.celt;
                before.start = 0;
                before.end = switch (toc.bandwidth) {
                    .nb => 13,
                    .mb, .wb => 17,
                    .swb => 19,
                    .fb => 21,
                };
                const n: usize = toc.frame_size;
                const lm: u2 = switch (n) {
                    120 => 0,
                    240 => 1,
                    480 => 2,
                    else => 3,
                };
                try list.append(gpa, .{ .pkt = p, .before = before, .n = n, .lm = lm, .c = if (toc.stereo) 2 else 1 });
            }
            _ = try dec.decode(p, &pcm);
        }
    }
    return list.toOwnedSlice(gpa);
}

fn sw(v: anytype) u32 {
    return @as(u24, @bitCast(@as(i24, @intCast(v))));
}

fn expectY(st: *h.emu.State, addr: u32, want: i32, what: []const u8, i: usize) !void {
    testing.expectEqual(want, h.sx16(st.getY(addr))) catch |e| {
        std.debug.print("{s}[{d}]\n", .{ what, i });
        return e;
    };
}

fn expectEnergies(st: *h.emu.State, old: *const energy.Bands, what: []const u8) !void {
    for (0..2 * nb) |i| {
        testing.expectEqual(sw(old[i]), st.readX(map.at("EB_OLD") + @as(u32, @intCast(i))) orelse 0xDEAD) catch |e| {
            std.debug.print("{s} energy {d}\n", .{ what, i });
            return e;
        };
    }
}

fn source(comptime stages: []const u8) []const u8 {
    return
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_celt.sm"
    \\.include "lib/opus_side.sm"
    \\.include "lib/opus_alloc.sm"
    \\.include "lib/opus_fine.sm"
    \\.include "lib/opus_pvq.sm"
    \\.include "lib/opus_vq.sm"
    \\.include "lib/opus_bands.sm"
    \\.include "lib/opus_music.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        cl_pin()
    \\
    ++ stages ++
        \\        x17.halt
        \\.include "lib/opus_rds.sm"
        \\.include "lib/opus_cls.sm"
        \\.include "lib/opus_bls.sm"
        \\
    ;
}

const stage_src = [_][]const u8{
    source("        celt_front()\n"),
    source("        celt_front()\n        celt_side()\n"),
    source("        celt_front()\n        celt_side()\n        celt_alloc()\n"),
    source("        celt_front()\n        celt_side()\n        celt_alloc()\n        celt_fine()\n"),
    source("        celt_front()\n        celt_side()\n        celt_alloc()\n        celt_fine()\n        celt_bands()\n"),
};

test "stereo CELT's energies and allocation decode as the oracle's" {
    const gpa = testing.allocator;
    var progs: [stage_src.len][]u32 = undefined;
    inline for (stage_src, 0..) |src, k| progs[k] = try h.assemble(gpa, src);
    defer for (progs) |p| gpa.free(p);
    const fs = try allFrames(gpa);
    defer gpa.free(fs);
    const s = try gpa.create(Snap);
    defer gpa.destroy(s);
    const c = try gpa.create(Celt);
    defer gpa.destroy(c);
    var stereo: usize = 0;
    var dual: usize = 0;
    var worst: u64 = 0;
    for (fs, 0..) |f, fi| {
        c.* = f.before;
        var d = range.Decoder.init(f.pkt[1..]);
        s.* = .{};
        frame(c, &d, f.pkt.len - 1, f.n, f.c, s);
        if (f.c == 2) stereo += 1;
        if (s.alloc.dual_stereo) dual += 1;
        for (progs, 0..) |prog, stage| {
            errdefer std.debug.print("frame {d} (C {d}), stage {d}\n", .{ fi, f.c, stage });
            var st: h.emu.State = .{ .map = player.tableFor(.music) };
            defer st.deinit(gpa);
            try player.stageFor(&st, gpa, .music);
            try twin.stageRange(&st, gpa, f.pkt, 1, range.Decoder.init(f.pkt[1..]));
            for (0..2 * nb) |i| try h.putX(&st, gpa, map.at("EB_OLD") + @as(u32, @intCast(i)), f.before.old_ebands[i]);
            try h.putX(&st, gpa, map.at("XQ_SH"), @intCast(f.before.rng >> 16));
            try h.putX(&st, gpa, map.at("XQ_SL"), @intCast(f.before.rng & 0xFFFF));
            for (0..960) |j| {
                const k: u32 = @intCast(j);
                try h.putX(&st, gpa, map.at("XS") + k, 0);
                try h.putX(&st, gpa, map.at("X2S") + k, 0);
            }
            for (0..624) |j| {
                const k: u32 = @intCast(j);
                try h.putX(&st, gpa, map.at("XNORM") + k, 0);
                try h.putX(&st, gpa, map.at("X2NORM") + k, 0);
            }
            const frame_len: i32 = @intCast(f.pkt.len - 1);
            const vals = [_]i32{ frame_len, @intCast(f.before.start), @intCast(f.before.end), f.lm, f.c, 1 - @as(i32, f.c), @as(i32, f.c) << 3 };
            inline for (.{ "CL_LEN", "CL_START", "CL_END", "CL_LM", "CL_C", "CL_C1", "CL_AF" }, 0..) |name, k| try h.putY(&st, gpa, map.at(name), vals[k]);
            const n = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
            try testing.expect(st.halted);
            worst = @max(worst, n);
            switch (stage) {
                0 => {
                    try expectEnergies(&st, &s.old_coarse, "coarse");
                    try twin.expectRange(&st, s.rd_coarse);
                },
                1 => {
                    for (f.before.start..f.before.end) |i| {
                        const k: u32 = @intCast(i);
                        try expectY(&st, map.at("CB_CAP") + k, s.cap[i], "cap", i);
                        try expectY(&st, map.at("CB_OFFS") + k, s.offsets[i], "offsets", i);
                    }
                    try expectY(&st, map.at("CL_TRIM"), s.alloc_trim, "trim", 0);
                    try twin.expectRange(&st, s.rd_trim);
                },
                2 => {
                    const a = &s.alloc;
                    try expectY(&st, map.at("CL_CODED"), a.coded_bands, "coded", 0);
                    try expectY(&st, map.at("CL_INT"), a.intensity, "intensity", 0);
                    try expectY(&st, map.at("CL_DUAL"), @intFromBool(a.dual_stereo), "dual", 0);
                    for (f.before.start..f.before.end) |i| {
                        const k: u32 = @intCast(i);
                        try expectY(&st, map.at("CB_PUL") + k, a.pulses[i], "bits", i);
                        try expectY(&st, map.at("CB_FQ") + k, a.fine_quant[i], "fine_quant", i);
                        try expectY(&st, map.at("CB_FP") + k, a.fine_priority[i], "fine_priority", i);
                    }
                    try testing.expectEqual(sw(a.balance), st.readX(map.at("XC_BAL")).?);
                    try twin.expectRange(&st, s.rd_alloc);
                },
                3 => {
                    try expectEnergies(&st, &s.old_fine, "fine");
                    try twin.expectRange(&st, s.rd_fine);
                },
                else => {
                    const m: usize = @as(usize, 1) << f.lm;
                    const top = m * @as(usize, @intCast(t.ebands[f.before.end]));
                    for (0..top) |j| {
                        for (0..f.c) |ch| {
                            const base: u32 = if (ch == 0) map.at("XS") else map.at("X2S");
                            testing.expectEqual(sw(s.x[ch * f.n + j]), st.readX(base + @as(u32, @intCast(j))) orelse 0xDEAD) catch |e| {
                                std.debug.print("channel {d} coefficient {d}\n", .{ ch, j });
                                return e;
                            };
                        }
                    }
                    for (f.before.start..f.before.end) |i| {
                        const k: u32 = @intCast(i);
                        try expectY(&st, map.at("CB_CM") + k, s.masks[i * f.c], "mask", i);
                        if (f.c == 2) try expectY(&st, map.at("CB_CM2") + k, s.masks[i * 2 + 1], "mask2", i);
                    }
                    try testing.expectEqual(s.seed >> 16, st.readX(map.at("XQ_SH")).?);
                    try testing.expectEqual(s.seed & 0xFFFF, st.readX(map.at("XQ_SL")).?);
                    try twin.expectRange(&st, s.rd_bands);
                },
            }
        }
    }
    try testing.expect(stereo > 200);
    report("stereo energies, allocation: {d} frames ({d} stereo, {d} dual), worst {d} bundles\n", .{ fs.len, stereo, dual, worst });
}

test "st_merge is the oracle's stereo_merge, one side empty included" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, source("        st_merge()\n"));
    defer gpa.free(prog);
    var rnd = std.Random.DefaultPrng.init(1);
    const r = rnd.random();
    var copies: usize = 0;
    for (0..400) |k| {
        errdefer std.debug.print("case {d}\n", .{k});
        const n: usize = ([_]usize{ 3, 4, 8, 16, 24, 48, 96, 176 })[k % 8];
        // x of unit norm (Q14), y the side's gain times x (one side all but empty) or its own
        const itheta: f64 = if (k % 3 == 0) 0.25 else 0.5 * r.float(f64);
        const mid: Word = fx.w(@as(i32, @intFromFloat(32767 * @cos(itheta * std.math.pi))));
        const side = @sin(itheta * std.math.pi);
        var a: [176]f64 = undefined;
        var b: [176]f64 = undefined;
        var ea: f64 = 0;
        var eb: f64 = 0;
        const noise: f64 = if (k % 2 == 0) 0.03 * r.float(f64) else 1;
        const flip: f64 = if (r.boolean()) 1 else -1;
        for (0..n) |j| {
            a[j] = r.floatNorm(f64);
            b[j] = flip * a[j] + noise * r.floatNorm(f64);
            ea += a[j] * a[j];
            eb += b[j] * b[j];
        }
        var x: [176]Word = undefined;
        var y: [176]Word = undefined;
        for (0..n) |j| {
            x[j] = fx.w(@as(i32, @intFromFloat(@round(16383 * a[j] / @sqrt(ea)))));
            y[j] = fx.w(@as(i32, @intFromFloat(@round(16383 * side * b[j] / @sqrt(eb)))));
        }
        var st: h.emu.State = .{ .map = player.tableFor(.music) };
        defer st.deinit(gpa);
        try player.stageFor(&st, gpa, .music);
        const at = 64;
        try h.putY(&st, gpa, map.at("YB_LO"), @intCast(map.at("XS") + at));
        try h.putY(&st, gpa, map.at("QB_N"), @intCast(n));
        try h.putY(&st, gpa, map.at("YB_MID"), mid);
        for (0..n) |j| {
            const q: u32 = @intCast(at + j);
            try h.putX(&st, gpa, map.at("XS") + q, x[j]);
            try h.putX(&st, gpa, map.at("X2S") + q, y[j]);
        }
        bands.stereoMerge(x[0..n], y[0..n], mid);
        if (std.mem.eql(Word, x[0..n], y[0..n])) copies += 1;
        _ = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 20);
        try testing.expect(st.halted);
        for (0..n) |j| {
            const q: u32 = @intCast(at + j);
            try testing.expectEqual(sw(x[j]), st.readX(map.at("XS") + q).?);
            try testing.expectEqual(sw(y[j]), st.readX(map.at("X2S") + q).?);
        }
    }
    try testing.expect(copies > 20);
    report("st_merge: 400 cases, {d} copies\n", .{copies});
}
