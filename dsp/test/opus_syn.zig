//! dsp/lib/opus_mdct.sm, opus_syn.sm against the oracle's CELT synthesis (ref/opus/celt/mdct.zig
//! `backward`, decoder.zig `synthesis` and `deemphasis`, postfilter.zig `comb`; RFC 6716 4.3.7,
//! 4.3.7.1) on modes.pkts's mono CELT frames: each stage from the twin's snapshot before
//! it (opus_twin.zig `frame`), its result compared word for word with the snapshot after it,
//! then the whole frame from the state before it.
const std = @import("std");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../opus_player.zig");
const syn = @import("../opus_syn.zig");
const pk = @import("opus_pkts.zig");
const twin = @import("opus_twin.zig");
const report = @import("stats.zig").report;

const testing = std.testing;
const Word = twin.fx.Word;

const Stage = enum { imdct, post, deemph, frame };

fn source(comptime text: []const u8) []const u8 {
    return
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_celt.sm"
    \\.include "lib/opus_syn.sm"
    \\.include "lib/opus_podcast.sm"
    \\.include "lib/opus_mdct.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        cl_pin()
    \\
    ++ text ++
        \\        x17.halt
        \\
    ;
}

fn body(comptime s: Stage) []const u8 {
    return switch (s) {
        .imdct => "        syn_size()\n        syn_imdct()\n        syn_clamp()\n",
        .post => "        syn_size()\n        syn_post()\n",
        .deemph => "        syn_size()\n        syn_deemph()\n",
        .frame => "        celt_synth()\n",
    };
}

fn expectX(st: *h.emu.State, base: u32, want: []const Word, what: []const u8, f: usize) !void {
    for (want, 0..) |v, k| {
        const got = st.readX(base + @as(u32, @intCast(k))) orelse 0xDEAD;
        if (got != @as(u24, @bitCast(v))) {
            std.debug.print("{s}: frame {d} word {d}: got {d} want {d}\n", .{ what, f, k, @as(i24, @bitCast(@as(u24, @truncate(got)))), v });
            return error.TestExpectedEqual;
        }
    }
}

fn expectY(st: *h.emu.State, base: u32, want: []const i32, what: []const u8, f: usize) !void {
    for (want, 0..) |v, k| {
        const got = h.sx16(st.getY(base + @as(u32, @intCast(k))));
        if (got != v) {
            std.debug.print("{s}: frame {d} word {d}: got {d} want {d}\n", .{ what, f, k, got, v });
            return error.TestExpectedEqual;
        }
    }
}

fn run(comptime stage: Stage) !void {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, comptime source(body(stage)));
    defer gpa.free(prog);
    const fs = try twin.allFrames(gpa);
    defer gpa.free(fs);
    const s = try gpa.create(twin.Snap);
    defer gpa.destroy(s);
    const c = try gpa.create(twin.Celt);
    defer gpa.destroy(c);
    var worst: [4][2]u64 = @splat(.{ 0, 0 });
    var combs: usize = 0;
    for (fs, 0..) |f, fi| {
        c.* = f.before;
        var d = twin.range.Decoder.init(f.pkt[1..]);
        s.* = .{};
        twin.frame(c, &d, f.pkt.len - 1, f.n, s);
        if (f.before.postfilter_gain != 0 or s.pf_gain != 0) combs += 1;
        var st: h.emu.State = .{};
        defer st.deinit(gpa);
        try player.stage(&st, gpa);
        try syn.stageState(&st, gpa, &f.before);
        try syn.stageFrame(&st, gpa, &s.freq, s.freq_e, s.transient, s.pf_pitch, s.pf_gain, s.pf_tapset, f.lm);
        const dm = map.at("DM");
        switch (stage) {
            .imdct => try h.putAllX(&st, gpa, dm, &s.mem_shifted),
            .post => try h.putAllX(&st, gpa, dm, &s.mem_imdct),
            .deemph => try h.putAllX(&st, gpa, dm, &s.mem_comb),
            .frame => {},
        }
        const cyc = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
        try testing.expect(st.halted);
        const k = @intFromBool(s.transient);
        worst[f.lm][k] = @max(worst[f.lm][k], cyc);
        const a = &s.after;
        // the old period compared raised to 15, the only way the comb reads it (the oracle
        // raises it in its state on LM 0, sm1 at the comb)
        const pf0 = h.sx16(st.getY(map.at("PF")));
        try h.putY(&st, gpa, map.at("PF"), @max(pf0, 15));
        const pf = [_]i32{ @max(a.postfilter_period_old, 15), a.postfilter_gain_old, @intCast(a.postfilter_tapset_old), a.postfilter_period, a.postfilter_gain, @intCast(a.postfilter_tapset) };
        switch (stage) {
            .imdct => try expectX(&st, dm, &s.mem_imdct, "imdct", fi),
            .post => {
                try expectX(&st, dm, &s.mem_comb, "comb", fi);
                try expectY(&st, map.at("PF"), &pf, "post-filter state", fi);
            },
            .deemph => {},
            .frame => {
                try expectX(&st, dm, &a.decode_mem[0], "decode_mem", fi);
                try expectY(&st, map.at("PF"), &pf, "post-filter state", fi);
            },
        }
        if (stage == .deemph or stage == .frame) {
            var pcm: [960]i32 = undefined;
            for (pcm[0..f.n], s.pcm[0..f.n]) |*o, v| o.* = v;
            try expectY(&st, map.at("OUT"), pcm[0..f.n], "pcm", fi);
            try expectX(&st, map.at("SX_DEM"), &.{a.preemph_mem[0]}, "preemph_mem", fi);
        }
    }
    report("syn {s}: {d} syllables, {d} frames ({d} filtered), worst bundles (long, transient) by LM {any}\n", .{ @tagName(stage), prog.len, fs.len, combs, worst });
}

test "syn_imdct inverts the coefficients as the oracle" {
    try run(.imdct);
}

test "syn_post combs decode_mem as the oracle" {
    try run(.post);
}

test "syn_deemph de-emphasises into the slot as the oracle" {
    try run(.deemph);
}

test "celt_synth synthesises the frame as the oracle" {
    try run(.frame);
}

test "syn_clamp saturates decode_mem as SIG_SAT" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, comptime source("        syn_size()\n        syn_clamp()\n"));
    defer gpa.free(prog);
    var st: h.emu.State = .{};
    defer st.deinit(gpa);
    const s: i32 = 4687500;
    const edges = [_]i32{ 0, 1, -1, s - 1, s, s + 1, -s + 1, -s, -s - 1, (1 << 23) - 1, -(1 << 23), 1 << 22, -(1 << 22) };
    var prng = std.Random.DefaultPrng.init(17);
    var in: [960]i32 = undefined;
    for (&in, 0..) |*v, k| v.* = if (k < edges.len) edges[k] else prng.random().intRangeAtMost(i32, -(1 << 23), (1 << 23) - 1);
    const dm = map.at("DM") + 1088;
    try syn.stage(&st, gpa); // SIG_SAT's constants
    try h.putY(&st, gpa, map.at("CL_LM"), 3);
    try h.putY(&st, gpa, map.at("SV_CLC"), 1); // armed: syn_clamp is a no-op at 0
    for (in, 0..) |v, k| try h.putX(&st, gpa, dm + @as(u32, @intCast(k)), @intCast(v));
    _ = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 20);
    try testing.expect(st.halted);
    for (in, 0..) |v, k| {
        const got: i24 = @bitCast(@as(u24, @truncate(st.readX(dm + @as(u32, @intCast(k))).?)));
        try testing.expectEqual(std.math.clamp(v, -s, s), @as(i32, got));
    }
}
