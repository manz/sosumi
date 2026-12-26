//! dsp/lib/opus_silk.sm against the twin (dsp/test/silk_twin.zig): every mono SILK call of the
//! SILK and hybrid fixtures, staged from the oracle's state before it, stage by stage (RFC 6716
//! 4.2.7: the header and LBRR frames, the indices, the pulses, the parameters). silk_dc.pkts
//! is 2 s of 6 kHz high-passed noise through ffmpeg's libopus (voip, 16 kbit/s, wideband):
//! its LPC filters' DC response sum falls below -32768, past a 16-bit word.
const std = @import("std");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../opus_player.zig");
const pk = @import("opus_pkts.zig");
const ot = @import("opus_twin.zig");
const twin = @import("silk_twin.zig");
const report = @import("stats.zig").report;

const testing = std.testing;

pub fn progSrc(comptime body: []const u8) []const u8 {
    return
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_silk.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\
    ++ body ++
        \\        x17.halt
        \\.include "lib/opus_rds.sm"
        \\.include "lib/opus_silks.sm"
        \\
    ;
}

fn putY(st: *h.emu.State, gpa: std.mem.Allocator, comptime name: []const u8, k: usize, v: i32) !void {
    try h.putY(st, gpa, map.at(name) + @as(u32, @intCast(k)), v);
}

fn getY(st: *h.emu.State, comptime name: []const u8, k: usize) i32 {
    const v = st.getY(map.at(name) + @as(u32, @intCast(k))) orelse 0xDEAD;
    return @as(i16, @bitCast(@as(u16, @truncate(v))));
}

/// The SILK state sm1 keeps across calls, from the oracle's, and the call's inputs.
pub fn stageState(st: *h.emu.State, gpa: std.mem.Allocator, si: *const twin.Silk, ctl: twin.Control) !void {
    const c = &si.ch[0];
    try putY(st, gpa, "SK_RATE", 0, @intCast(ctl.internal_rate / 1000));
    try putY(st, gpa, "SK_PMS", 0, @intCast(ctl.payload_ms));
    try putY(st, gpa, "SK_FIRST", 0, @intFromBool(ctl.first_frame));
    try putY(st, gpa, "SK_FS", 0, c.fs_khz);
    try putY(st, gpa, "SK_NSUB", 0, @intCast(c.ps.nb_subfr));
    try putY(st, gpa, "SK_NFPP", 0, @intCast(c.n_frames_per_packet));
    try putY(st, gpa, "SK_NFD", 0, @intCast(c.n_frames_decoded));
    try putY(st, gpa, "SK_LEN", 0, @intCast(c.frame_length));
    if (c.fs_khz != 0) {
        // the rate's configuration and contour rows, as the set-up copied them
        const r: u32 = c.fs_khz / 4 - 2;
        for (0..20) |k| try putY(st, gpa, "SK_CFG", k, getY(st, "ST_CFG", 20 * r + k));
        const ci: usize = 2 * @as(usize, @intFromBool(c.fs_khz == 8)) + @intFromBool(c.ps.nb_subfr == 4);
        for (0..4) |k| try putY(st, gpa, "SK_CONT", k, getY(st, "ST_CTAB", 4 * ci + k));
    }
    try putY(st, gpa, "SK_PST", 0, @backingInt(c.ps.ec_prev_signal_type));
    try putY(st, gpa, "SK_PLAG", 0, c.ps.ec_prev_lag_index);
    try putY(st, gpa, "SK_LGI", 0, c.ps.last_gain_index);
    try putY(st, gpa, "SK_FFAR", 0, @intFromBool(c.ps.first_frame_after_reset));
    for (0..16) |k| try putY(st, gpa, "SK_PNLSF", k, c.ps.prev_nlsf_q15[k]);
    // the synthesis' state: out_buf, slpc_q14 two-word, prev_gain_q16 as m 2^e
    for (0..480) |k| try putY(st, gpa, "SK_OB", k, c.core.out_buf[k]);
    for (0..16) |k| {
        const v = c.core.slpc_q14[k];
        try putY(st, gpa, "SK_SLPC", 2 * k, v >> 16);
        try putY(st, gpa, "SK_SLPC", 2 * k + 1, (v & 0xFFFF) - 32768);
    }
    const g: u32 = @intCast(c.core.prev_gain_q16);
    const e: u5 = @intCast(31 - @clz(g) - 7);
    try putY(st, gpa, "SK_PGM", 0, @intCast(g >> e));
    try putY(st, gpa, "SK_PGE", 0, e);
    // the resampler's state, the sample before the frame; the output at OUT
    for (0..6) |k| {
        const v = c.resampler.s_iir[k];
        try putY(st, gpa, "SK_RIIR", 2 * k, v >> 16);
        try putY(st, gpa, "SK_RIIR", 2 * k + 1, (v & 0xFFFF) - 32768);
    }
    for (0..16) |k| try putY(st, gpa, "SK_RDB", k, c.resampler.delay_buf[k]);
    for (0..8) |k| try putY(st, gpa, "SK_RFIR", k, c.resampler.s_fir[k]);
    try putY(st, gpa, "SK_SMID", 0, si.stereo.s_mid[1]);
    try putY(st, gpa, "SK_OUTA", 0, @intCast(map.at("OUT")));
    for (0..3) |k| {
        try putY(st, gpa, "SK_VAD", k, @intFromBool(c.vad_flags[k]));
        try putY(st, gpa, "SK_LBRR", k, @intFromBool(c.lbrr_flags[k]));
    }
}

fn expectEq(want: i32, got: i32, what: []const u8, k: usize) !void {
    testing.expectEqual(want, got) catch |e| {
        std.debug.print("{s}[{d}]\n", .{ what, k });
        return e;
    };
}

/// Checks the indices and pulses after the entropy stage.
fn expectEntropy(st: *h.emu.State, s: *const twin.Snap, len: usize, nsub: usize) !void {
    const ix = s.ix;
    try expectEq(@as(i32, @backingInt(ix.signal_type)) * 2 + ix.quant_offset_type, getY(st, "SK_TYPE", 0), "type", 0);
    for (0..nsub) |k| try expectEq(ix.gains[k], getY(st, "SK_GI", k), "gains", k);
    try expectEq(ix.nlsf_interp_q2, getY(st, "SK_INTERP", 0), "interp", 0);
    for (0..17) |k| {
        if (k > s.ps_idx.lpc_order) break;
        try expectEq(ix.nlsf[k], getY(st, "SK_NI", k), "nlsf", k);
    }
    if (ix.signal_type == .voiced) {
        try expectEq(ix.lag, getY(st, "SK_LAG", 0), "lag", 0);
        try expectEq(ix.contour, getY(st, "SK_CTR", 0), "contour", 0);
        try expectEq(ix.per_index, getY(st, "SK_PER", 0), "per", 0);
        for (0..nsub) |k| try expectEq(ix.ltp[k], getY(st, "SK_LTPI", k), "ltp", k);
        try expectEq(ix.ltp_scale_index, getY(st, "SK_LSC", 0), "ltp_scale", 0);
    }
    try expectEq(ix.seed, getY(st, "SK_SEED", 0), "seed", 0);
    for (0..len) |k| try expectEq(s.pulses[k], getY(st, "SK_PUL", k), "pulse", k);
    try expectEq(@backingInt(s.ps_par.ec_prev_signal_type), getY(st, "SK_PST", 0), "prev type", 0);
    try expectEq(s.ps_par.ec_prev_lag_index, getY(st, "SK_PLAG", 0), "prev lag", 0);
}

fn get2(st: *h.emu.State, comptime name: []const u8, k: usize) i32 {
    const hi = getY(st, name, 2 * k);
    const lo = getY(st, name, 2 * k + 1) + 32768;
    return @bitCast(@as(u32, @bitCast(hi)) << 16 | @as(u32, @intCast(lo)));
}

/// Checks the frame's parameters (params.zig decodeParameters).
fn expectParams(st: *h.emu.State, s: *const twin.Snap, nsub: usize, order: usize) !void {
    const c = &s.ctl;
    for (0..nsub) |k| try expectEq(c.gains_q16[k], get2(st, "SK_G2", k), "gains_q16", k);
    try expectEq(s.ps_after.last_gain_index, getY(st, "SK_LGI", 0), "last_gain_index", 0);
    for (0..order) |k| try expectEq(s.ps_after.prev_nlsf_q15[k], getY(st, "SK_PNLSF", k), "prev_nlsf", k);
    for ([2]usize{ 1, 0 }) |j| for (0..order) |k| try expectEq(c.pred_coef_q12[j][k], getY(st, "SK_AQ", 16 * j + k), if (j == 0) "a_q12[0]" else "a_q12[1]", k);
    for (0..nsub) |k| try expectEq(c.pitch_l[k], getY(st, "SK_PIT", k), "pitch_l", k);
    for (0..5 * nsub) |k| try expectEq(c.ltp_coef_q14[k], getY(st, "SK_LTPC", k), "ltp_coef", k);
    try expectEq(c.ltp_scale_q14, getY(st, "SK_LSQ", 0), "ltp_scale", 0);
}

/// Checks the frame at the internal rate and the synthesis' state after it (core.zig decode).
fn expectCore(st: *h.emu.State, s: *const twin.Snap, len: usize) !void {
    for (0..len) |k| try expectEq(s.xq[k], getY(st, "SK_XQ", 2 + k), "xq", k);
    const a = &s.core_after;
    for (0..16) |k| try expectEq(a.slpc_q14[k], get2(st, "SK_SLPC", k), "slpc", k);
    for (0..480) |k| try expectEq(a.out_buf[k], getY(st, "SK_OB", k), "out_buf", k);
    const g: u32 = @intCast(a.prev_gain_q16);
    const e: u5 = @intCast(31 - @clz(g) - 7);
    try expectEq(@intCast(g >> e), getY(st, "SK_PGM", 0), "prev_gain m", 0);
    try expectEq(e, getY(st, "SK_PGE", 0), "prev_gain e", 0);
    try expectEq(0, getY(st, "SK_FFAR", 0), "first_frame_after_reset", 0);
}

/// Checks the 48 kHz output and the resampler's state after it (resampler.zig run).
fn expectOut(st: *h.emu.State, s: *const twin.Snap, len: usize) !void {
    const r = &s.rs_after;
    for (0..6) |k| try expectEq(r.s_iir[k], get2(st, "SK_RIIR", k), "s_iir", k);
    for (0..16) |k| try expectEq(r.delay_buf[k], getY(st, "SK_RDB", k), "delay_buf", k);
    for (0..8) |k| try expectEq(r.s_fir[k], getY(st, "SK_RFIR", k), "s_fir", k);
    try expectEq(s.xq[len - 1], getY(st, "SK_SMID", 0), "s_mid", 1);
    for (0..s.n_out) |k| try expectEq(s.out[k], getY(st, "OUT", k), "out", k);
}

const Check = enum { entropy, params, core, out };

fn runFile(gpa: std.mem.Allocator, prog: []const u32, bytes: []const u8, worst: *u64, check: Check) !usize {
    const pkts = try pk.split(gpa, bytes);
    defer gpa.free(pkts);
    const cs = try twin.calls(gpa, pkts);
    defer gpa.free(cs);
    for (cs, 0..) |c, ci| try runCall(gpa, prog, c, ci, worst, check);
    return cs.len;
}

/// One SILK call from the state before it, checked against the twin.
fn runCall(gpa: std.mem.Allocator, prog: []const u32, c: twin.Call, ci: usize, worst: *u64, check: Check) !void {
    const s = try gpa.create(twin.Snap);
    defer gpa.destroy(s);
    const si = try gpa.create(twin.Silk);
    defer gpa.destroy(si);
    si.* = c.before;
    var d = c.rd;
    s.* = .{};
    var out: [960]i16 = undefined;
    _ = try twin.call(si, c.ctl, &d, &out, s);
    var st: h.emu.State = .{};
    defer st.deinit(gpa);
    try player.stage(&st, gpa);
    try ot.stageRange(&st, gpa, c.pkt, 1, c.rd);
    try stageState(&st, gpa, &c.before, c.ctl);
    const n = h.emu.runFrom(gpa, &st, prog, 0, 1 << 24) catch |e| {
        std.debug.print("call {d}: {s} at pc {d}\n", .{ ci, @errorName(e), st.pc });
        return e;
    };
    if (!st.halted) std.debug.print("call {d}: not halted at pc {d}\n", .{ ci, st.pc });
    try testing.expect(st.halted);
    worst.* = @max(worst.*, n);
    errdefer std.debug.print("call {d}: lbrr frames {d}\n", .{ ci, s.lbrr_frames });
    switch (check) {
        .entropy => {
            try expectEntropy(&st, s, si.ch[0].frame_length, si.ch[0].ps.nb_subfr);
            try ot.expectRange(&st, s.rd_pulses);
        },
        .params => try expectParams(&st, s, si.ch[0].ps.nb_subfr, s.ps_idx.lpc_order),
        .core => try expectCore(&st, s, si.ch[0].frame_length),
        .out => {
            try expectOut(&st, s, si.ch[0].frame_length);
            try expectEq(@intCast(si.ch[0].n_frames_decoded), getY(&st, "SK_NFD", 0), "n_frames_decoded", 0);
        },
    }
}

test "silk_entropy decodes the header, LBRR frames, indices and pulses as the twin" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, progSrc(
        \\        silk_setup()
        \\        silk_entropy()
        \\
    ));
    defer gpa.free(prog);
    var worst: u64 = 0;
    inline for (.{ "modes.pkts", "silk_wb.pkts", "silk_wb10.pkts", "silk_wb60.pkts", "silk_nb.pkts", "silk_mb.pkts", "silk_dc.pkts" }) |f| {
        const n = try runFile(gpa, prog, @embedFile(f), &worst, .entropy);
        report("silk_entropy {s}: {d} calls\n", .{ f, n });
    }
    report("silk_entropy: worst {d} bundles\n", .{worst});
}

test "silk_params decodes gains, LPC filters, pitch lags and LTP filters as the twin" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, progSrc(
        \\        silk_setup()
        \\        silk_entropy()
        \\        silk_params()
        \\
    ));
    defer gpa.free(prog);
    var worst: u64 = 0;
    inline for (.{ "silk_wb.pkts", "silk_wb10.pkts", "silk_wb60.pkts", "modes.pkts", "silk_nb.pkts", "silk_mb.pkts", "silk_dc.pkts" }) |f| {
        const n = try runFile(gpa, prog, @embedFile(f), &worst, .params);
        report("silk_params {s}: {d} calls\n", .{ f, n });
    }
    report("silk_params: worst {d} bundles\n", .{worst});
    const base = try h.assemble(gpa, progSrc(""));
    defer gpa.free(base);
    report("silk_params: {d} syllables over the bare program\n", .{prog.len - base.len});
}

test "silk_params calls a filter unstable from 0.99975 on, as the twin" {
    // LPC_inverse_pred_gain's limit is 16773022 in Q24. These previous NLSFs, found by random
    // search, interpolate with silk_wb.pkts' call 39 to a filter that is unstable only by a
    // coefficient at most 256 above it: a limit that little too high lets it pass unexpanded.
    const prev = [16]i16{ 1007, 3592, 6445, 9739, 10698, 14419, 17040, 17165, 17265, 17365, 18770, 22143, 23674, 25795, 28702, 29051 };
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, progSrc(
        \\        silk_setup()
        \\        silk_entropy()
        \\        silk_params()
        \\
    ));
    defer gpa.free(prog);
    const pkts = try pk.split(gpa, @embedFile("silk_wb.pkts"));
    defer gpa.free(pkts);
    const cs = try twin.calls(gpa, pkts);
    defer gpa.free(cs);
    var worst: u64 = 0;
    var c = cs[39];
    c.before.ch[0].ps.prev_nlsf_q15 = prev;
    try runCall(gpa, prog, c, 39, &worst, .params);
}

test "silk_params expands random filters until stable, as the twin" {
    // Random previous NLSFs interpolate with silk_wb.pkts' call 39 to filters that leave
    // LPC_inverse_pred_gain by each of its exits, the gain's at any order among them.
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, progSrc(
        \\        silk_setup()
        \\        silk_entropy()
        \\        silk_params()
        \\
    ));
    defer gpa.free(prog);
    const pkts = try pk.split(gpa, @embedFile("silk_wb.pkts"));
    defer gpa.free(pkts);
    const cs = try twin.calls(gpa, pkts);
    defer gpa.free(cs);
    var worst: u64 = 0;
    var c = cs[39];
    var prng = std.Random.DefaultPrng.init(3);
    for (0..200) |ci| {
        var prev: [16]i16 = undefined;
        for (&prev) |*v| v.* = prng.random().intRangeAtMost(i16, 600, 32000);
        std.mem.sort(i16, &prev, {}, std.sort.asc(i16));
        c.before.ch[0].ps.prev_nlsf_q15 = prev;
        try runCall(gpa, prog, c, ci, &worst, .params);
    }
}

test "silk_core synthesizes the frame and keeps its state as the twin" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, progSrc(
        \\        silk_setup()
        \\        silk_entropy()
        \\        silk_params()
        \\        silk_core()
        \\
    ));
    defer gpa.free(prog);
    var worst: u64 = 0;
    inline for (.{ "silk_wb.pkts", "silk_wb10.pkts", "silk_wb60.pkts", "modes.pkts", "silk_nb.pkts", "silk_mb.pkts", "silk_dc.pkts" }) |f| {
        const n = try runFile(gpa, prog, @embedFile(f), &worst, .core);
        report("silk_core {s}: {d} calls\n", .{ f, n });
    }
    report("silk_core: worst {d} bundles\n", .{worst});
    const base = try h.assemble(gpa, progSrc(""));
    defer gpa.free(base);
    report("silk_core: {d} syllables over the bare program\n", .{prog.len - base.len});
}

test "silk_decode makes the twin's 48 kHz output and resampler state" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, progSrc(
        \\        silk_decode()
        \\
    ));
    defer gpa.free(prog);
    var worst: u64 = 0;
    inline for (.{ "silk_wb.pkts", "silk_wb10.pkts", "silk_wb60.pkts", "modes.pkts", "silk_nb.pkts", "silk_mb.pkts", "silk_dc.pkts" }) |f| {
        const n = try runFile(gpa, prog, @embedFile(f), &worst, .out);
        report("silk_decode {s}: {d} calls\n", .{ f, n });
    }
    report("silk_decode: worst {d} bundles\n", .{worst});
    const base = try h.assemble(gpa, progSrc(""));
    defer gpa.free(base);
    report("silk_decode: {d} syllables over the bare program\n", .{prog.len - base.len});
}

// profile_on: the worst silk_decode call of the WB fixtures, its bundles by macro line.
const profile_on = false;
test "silk_decode profile" {
    if (!profile_on) return;
    const gpa = testing.allocator;
    var sites: std.ArrayList(h.Site) = .empty;
    defer sites.deinit(gpa);
    const prog = try h.assembleSites(gpa, progSrc(
        \\        silk_decode()
        \\
    ), &sites);
    defer gpa.free(prog);
    const prof = try gpa.alloc(u64, prog.len);
    defer gpa.free(prof);
    const best = try gpa.alloc(u64, prog.len);
    defer gpa.free(best);
    var worst: u64 = 0;
    inline for (.{ "silk_wb.pkts", "silk_wb10.pkts", "silk_wb60.pkts", "modes.pkts" }) |f| {
        const pkts = try pk.split(gpa, @embedFile(f));
        defer gpa.free(pkts);
        const cs = try twin.calls(gpa, pkts);
        defer gpa.free(cs);
        for (cs) |c| {
            var st: h.emu.State = .{};
            defer st.deinit(gpa);
            @memset(prof, 0);
            st.profile = prof;
            try player.stage(&st, gpa);
            try ot.stageRange(&st, gpa, c.pkt, 1, c.rd);
            try stageState(&st, gpa, &c.before, c.ctl);
            const n = h.emu.runFrom(gpa, &st, prog, 0, 1 << 24) catch 1 << 24;
            if (n > worst) {
                worst = n;
                @memcpy(best, prof);
            }
        }
    }
    std.debug.print("profile: worst {d}\n", .{worst});
    for (sites.items) |s| {
        const fl = s.file.get();
        const fk: u8 = if (std.mem.endsWith(u8, fl, "opus_silk.sm")) 0 else if (std.mem.endsWith(u8, fl, "opus_silks.sm")) 2 else if (std.mem.endsWith(u8, fl, "opus_rds.sm")) 3 else 1;
        std.debug.print("S {d} {d} {d} {d} {d}\n", .{ s.pc, s.line, s.call_line, fk, if (s.pc < best.len) best[s.pc] else 0 });
    }
    var lines = std.AutoHashMap(usize, u64).init(gpa);
    defer lines.deinit();
    var calls = std.AutoHashMap(usize, u64).init(gpa);
    defer calls.deinit();
    for (sites.items) |s| {
        if (s.pc >= best.len or best[s.pc] == 0) continue;
        const fl = s.file.get();
        const key = s.line + (if (std.mem.endsWith(u8, fl, "opus_silk.sm")) @as(usize, 0) else if (std.mem.endsWith(u8, fl, "opus_silks.sm")) @as(usize, 200000) else if (std.mem.endsWith(u8, fl, "opus_rds.sm")) @as(usize, 300000) else 100000);
        (try lines.getOrPutValue(key, 0)).value_ptr.* += best[s.pc];
        (try calls.getOrPutValue(s.call_line, 0)).value_ptr.* += best[s.pc];
    }
    var it = lines.iterator();
    while (it.next()) |e| if (e.value_ptr.* * 2000 >= worst) std.debug.print("line {d}: {d}\n", .{ e.key_ptr.*, e.value_ptr.* });
    var ic = calls.iterator();
    while (ic.next()) |e| if (e.value_ptr.* * 100 >= worst) std.debug.print("call {d}: {d}\n", .{ e.key_ptr.*, e.value_ptr.* });
}

test "silk syllables by stage" {
    const gpa = testing.allocator;
    const base = try h.assemble(gpa, progSrc(""));
    defer gpa.free(base);
    inline for (.{ "silk_setup()", "silk_entropy()", "silk_params()", "silk_core()", "silk_resample()", "silk_decode()" }) |m| {
        const p = try h.assemble(gpa, progSrc("        " ++ m ++ "\n"));
        defer gpa.free(p);
        report("syllables {s}: {d}\n", .{ m, p.len - base.len });
    }
    const pre =
        \\.include "lib/bitcore.sm"
        \\.include "lib/mem.sm"
        \\.include "lib/opus_map.sm"
        \\.include "lib/opus_rd.sm"
        \\.include "lib/opus_silk.sm"
        \\dsp_entry:
        \\        x17.halt
        \\.include "lib/opus_rds.sm"
        \\
    ;
    const a = try h.assemble(gpa, pre);
    defer gpa.free(a);
    const b = try h.assemble(gpa, pre ++ ".include \"lib/opus_silks.sm\"\n");
    defer gpa.free(b);
    report("syllables leaves (opus_silks.sm): {d}\n", .{b.len - a.len});
}
