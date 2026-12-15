//! SILK's tables in sm1's Y memory (dsp/lib/opus_silk.sm, "Y: tables"), from
//! ref/opus/silk/tables.zig (libopus silk/tables_*.c, BSD-3): icdfs one byte a word, the
//! shell tree's node order, and the per-rate configuration rows the set-up copies.
const std = @import("std");
const h = @import("harness.zig");
const map = @import("map.zig");
const opus = @import("opus");

const t = opus.silk.tables;

fn put(st: *h.emu.State, gpa: std.mem.Allocator, at: u32, v: i32) !void {
    try h.putY(st, gpa, at, v);
}

fn putAt(st: *h.emu.State, gpa: std.mem.Allocator, at: u32, bytes: []const u8) !void {
    for (bytes, 0..) |b, k| try put(st, gpa, at + @as(u32, @intCast(k)), b);
}

/// Stages every SILK table.
pub fn stage(st: *h.emu.State, gpa: std.mem.Allocator) !void {
    const A = struct {
        fn at(comptime name: []const u8) u32 {
            return map.at(name);
        }
    };
    for (t.gain_icdf, 0..) |row, k| try putAt(st, gpa, A.at("ST_GAIN") + 8 * @as(u32, @intCast(k)), &row);
    try putAt(st, gpa, A.at("ST_DGAIN"), &t.delta_gain_icdf);
    try putAt(st, gpa, A.at("ST_U8"), &t.uniform8_icdf);
    try putAt(st, gpa, A.at("ST_U6"), &t.uniform6_icdf);
    try putAt(st, gpa, A.at("ST_U4"), &t.uniform4_icdf);
    try putAt(st, gpa, A.at("ST_TVAD"), &t.type_offset_vad_icdf);
    try putAt(st, gpa, A.at("ST_TNV"), &t.type_offset_no_vad_icdf);
    try putAt(st, gpa, A.at("ST_INTERP"), &t.nlsf_interp_icdf);
    try putAt(st, gpa, A.at("ST_EXT"), &t.nlsf_ext_icdf);
    try putAt(st, gpa, A.at("ST_LAGI"), &t.pitch_lag_icdf);
    try putAt(st, gpa, A.at("ST_PDEL"), &t.pitch_delta_icdf);
    try putAt(st, gpa, A.at("ST_CONT"), &t.pitch_contour_icdf);
    try putAt(st, gpa, A.at("ST_CONTNB"), &t.pitch_contour_nb_icdf);
    try putAt(st, gpa, A.at("ST_CONT10"), &t.pitch_contour_10ms_icdf);
    try putAt(st, gpa, A.at("ST_CONT10NB"), &t.pitch_contour_10ms_nb_icdf);
    try putAt(st, gpa, A.at("ST_PER"), &t.ltp_per_index_icdf);
    try putAt(st, gpa, A.at("ST_LTPG"), &t.ltp_gain_icdf_0);
    try putAt(st, gpa, A.at("ST_LTPG") + 8, &t.ltp_gain_icdf_1);
    try putAt(st, gpa, A.at("ST_LTPG") + 24, &t.ltp_gain_icdf_2);
    try putAt(st, gpa, A.at("ST_LSCI"), &t.ltp_scale_icdf);
    try putAt(st, gpa, A.at("ST_LBRR2"), &t.lbrr_flags_2_icdf);
    try putAt(st, gpa, A.at("ST_LBRR3"), &t.lbrr_flags_3_icdf);
    try putAt(st, gpa, A.at("ST_RATE"), &t.rate_levels_icdf);
    try putAt(st, gpa, A.at("ST_PPB"), &t.pulses_per_block_icdf);
    try putAt(st, gpa, A.at("ST_SH0"), &t.shell_table0);
    try putAt(st, gpa, A.at("ST_SH1"), &t.shell_table1);
    try putAt(st, gpa, A.at("ST_SH2"), &t.shell_table2);
    try putAt(st, gpa, A.at("ST_SH3"), &t.shell_table3);
    try putAt(st, gpa, A.at("ST_SOFF"), &t.shell_offsets);
    try putAt(st, gpa, A.at("ST_SIGN"), &t.sign_icdf);
    try putAt(st, gpa, A.at("ST_LSB"), &t.lsb_icdf);
    // shell_coder.c's decoding order over the heap of nodes (children 2n, 2n + 1)
    const order = [15]u8{ 1, 2, 4, 8, 9, 5, 10, 11, 3, 6, 12, 13, 7, 14, 15 };
    for (order, 0..) |n, k| {
        const tab = if (n == 1) A.at("ST_SH3") else if (n < 4) A.at("ST_SH2") else if (n < 8) A.at("ST_SH1") else A.at("ST_SH0");
        try put(st, gpa, A.at("ST_SHORD") + 2 * @as(u32, @intCast(k)), n);
        try put(st, gpa, A.at("ST_SHORD") + 2 * @as(u32, @intCast(k)) + 1, @intCast(tab - 1));
    }
    try putAt(st, gpa, A.at("ST_NB_CB1"), &t.nb_cb1_icdf);
    try putAt(st, gpa, A.at("ST_NB_ECI"), &t.nb_cb2_icdf);
    try putAt(st, gpa, A.at("ST_NB_SEL"), &t.nb_cb2_select);
    try putAt(st, gpa, A.at("ST_NB_PRED"), &t.nb_pred_q8);
    try putAt(st, gpa, A.at("ST_WB_CB1"), &t.wb_cb1_icdf);
    try putAt(st, gpa, A.at("ST_WB_ECI"), &t.wb_cb2_icdf);
    try putAt(st, gpa, A.at("ST_WB_SEL"), &t.wb_cb2_select);
    try putAt(st, gpa, A.at("ST_WB_PRED"), &t.wb_pred_q8);
    std.debug.assert(A.at("ST_WB_PRED") + t.wb_pred_q8.len == A.at("ST_CFG"));
    // per rate, SK_CFG's 20 words (decoder_set_fs.c, resampler.c's init)
    for ([3]u8{ 8, 12, 16 }, 0..) |fs, r| {
        const wb = fs == 16;
        const rs = opus.resampler.Resampler.init(@as(u32, fs) * 1000);
        const row = [20]i32{
            5 * @as(i32, fs),
            20 * @as(i32, fs),
            if (wb) 16 else 10,
            @intCast((if (wb) A.at("ST_WB_CB1") else A.at("ST_NB_CB1")) - 1),
            @intCast((if (wb) A.at("ST_WB_ECI") else A.at("ST_NB_ECI")) - 1),
            @intCast(if (wb) A.at("ST_WB_SEL") else A.at("ST_NB_SEL")),
            @intCast(if (wb) A.at("ST_WB_PRED") else A.at("ST_NB_PRED")),
            @intCast(if (wb) A.at("ST_WB_Q8") else A.at("ST_NB_Q8")),
            @intCast(if (wb) A.at("ST_WB_W") else A.at("ST_NB_W")),
            @intCast(if (wb) A.at("ST_WB_DMIN") else A.at("ST_NB_DMIN")),
            if (wb) t.nlsf_cb_wb.quant_step_size_q16 else t.nlsf_cb_nb_mb.quant_step_size_q16,
            @intCast((switch (fs) {
                8 => A.at("ST_U4"),
                12 => A.at("ST_U6"),
                else => A.at("ST_U8"),
            }) - 1),
            fs / 2,
            rs.input_delay,
            rs.inv_ratio_q16 >> 16,
            rs.inv_ratio_q16 & 0xFFFF,
            @intCast((if (wb) A.at("ST_ORD16") else A.at("ST_ORD10")) - 1),
            2 * @as(i32, fs),
            18 * @as(i32, fs),
            0,
        };
        for (row, 0..) |v, k| try put(st, gpa, A.at("ST_CFG") + 20 * @as(u32, @intCast(r)) + @as(u32, @intCast(k)), v);
    }
    // per 2 (8 kHz) + (4 subframes), SK_CONT's 4 words (decoder_set_fs.c, decode_pitch.c)
    const lags = A.at("ST_LAGS");
    const ctab = [4][3]i32{
        .{ @intCast(A.at("ST_CONT10") - 1), 12, @intCast(lags + 6 - 1) },
        .{ @intCast(A.at("ST_CONT") - 1), 34, @intCast(lags + 74 - 1) },
        .{ @intCast(A.at("ST_CONT10NB") - 1), 3, @intCast(lags - 1) },
        .{ @intCast(A.at("ST_CONTNB") - 1), 11, @intCast(lags + 30 - 1) },
    };
    for (ctab, 0..) |row, r| for (row, 0..) |v, k| {
        try put(st, gpa, A.at("ST_CTAB") + 4 * @as(u32, @intCast(r)) + @as(u32, @intCast(k)), v);
    };
    std.debug.assert(A.at("ST_CTAB") + 16 == A.at("ST_NB_Q8"));
    // the NLSF codebooks: cb1_q8 two bytes a word, the weights, delta_min with its last less 1
    for ([2]*const t.NlsfCb{ &t.nlsf_cb_nb_mb, &t.nlsf_cb_wb }, [2][]const u8{ "ST_NB_Q8", "ST_WB_Q8" }, 0..) |cb, _, i| {
        const q8 = if (i == 0) A.at("ST_NB_Q8") else A.at("ST_WB_Q8");
        const w = if (i == 0) A.at("ST_NB_W") else A.at("ST_WB_W");
        const dm = if (i == 0) A.at("ST_NB_DMIN") else A.at("ST_WB_DMIN");
        var k: usize = 0;
        while (k < cb.cb1_q8.len) : (k += 2) try put(st, gpa, q8 + @as(u32, @intCast(k / 2)), @as(i32, cb.cb1_q8[k]) << 8 | cb.cb1_q8[k + 1]);
        for (cb.cb1_wght_q9, 0..) |v, j| try put(st, gpa, w + @as(u32, @intCast(j)), v);
        for (cb.delta_min_q15, 0..) |v, j| try put(st, gpa, dm + @as(u32, @intCast(j)), if (j == cb.order) v - 1 else v);
    }
    std.debug.assert(A.at("ST_WB_DMIN") + 17 == A.at("ST_COS"));
    for (t.lsf_cos_q12, 0..) |v, j| try put(st, gpa, A.at("ST_COS") + @as(u32, @intCast(j)), v);
    var at = A.at("ST_LTPVQ");
    for (t.ltp_vq_q7) |row| for (row) |v| {
        try put(st, gpa, at, @as(i32, v) << 7);
        at += 1;
    };
    std.debug.assert(at == A.at("ST_LAGS"));
    for ([_][]const i8{ &t.cb_lags_stage2_10ms, &t.cb_lags_stage3_10ms, &t.cb_lags_stage2, &t.cb_lags_stage3 }) |row| for (row) |v| {
        try put(st, gpa, at, v);
        at += 1;
    };
    std.debug.assert(at == A.at("ST_QOFF"));
    for (t.quant_offsets_q10, 0..) |v, j| try put(st, gpa, A.at("ST_QOFF") + @as(u32, @intCast(j)), v);
    for (t.ltp_scales_q14, 0..) |v, j| try put(st, gpa, A.at("ST_LSCL") + @as(u32, @intCast(j)), v);
    const ord16 = [16]u8{ 0, 15, 8, 7, 4, 11, 12, 3, 2, 13, 10, 5, 6, 9, 14, 1 };
    const ord10 = [10]u8{ 0, 9, 6, 3, 4, 5, 8, 1, 2, 7 };
    try putAt(st, gpa, A.at("ST_ORD16"), &ord16);
    try putAt(st, gpa, A.at("ST_ORD10"), &ord10);
    // log2lin of each gain index: gain m 2^e, m | e << 8
    for (0..64) |p| {
        const lg = opus.silk.wide.smulwb(1907825, @intCast(p)) + 2090;
        const g = opus.silk.params.log2lin(lg);
        const e: u5 = @intCast((lg >> 7) - 7);
        const m = g >> e;
        std.debug.assert(m << e == g and m >= 128 and m < 256);
        try put(st, gpa, A.at("ST_GTAB") + @as(u32, @intCast(p)), m | @as(i32, e) << 8);
    }
    for (t.up2_hq_0 ++ t.up2_hq_1, 0..) |v, j| try put(st, gpa, A.at("ST_UP2") + @as(u32, @intCast(j)), v);
    std.debug.assert(A.at("ST_UP2") + 6 == A.at("SKT_END"));
    // the resampler's FIR as one coefficient stream a rate (NB, MB, WB): for data word t of a
    // group's window, the taps of its outputs (window offset, phase); a tap's coefficient
    // c(ti, u) = frac_fir_12[ti][u] (u < 4), [11 - ti][7 - u]; entry 27 repeats entry 0
    const groups = [3][3]?[2]u8{
        .{ .{ 0, 0 }, .{ 0, 4 }, .{ 0, 8 } },
        .{ .{ 0, 0 }, .{ 0, 6 }, null },
        .{ .{ 0, 0 }, .{ 0, 8 }, .{ 1, 4 } },
    };
    for (groups, 0..) |g, r| {
        var row: [28]i32 = undefined;
        for (0..9) |dt| for (g, 0..) |o, k| {
            row[3 * dt + k] = if (o) |w| blk: {
                if (dt < w[0] or dt - w[0] >= 8) break :blk 0;
                const u = dt - w[0];
                const ti: usize = w[1];
                break :blk if (u < 4) t.frac_fir_12[4 * ti + u] else t.frac_fir_12[4 * (11 - ti) + 7 - u];
            } else 0;
        };
        row[27] = row[0];
        for (row, 0..) |v, j| try put(st, gpa, A.at("ST_RSC") + @as(u32, @intCast(28 * r + j)), v);
    }
}
