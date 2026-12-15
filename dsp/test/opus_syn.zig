//! dsp/lib/opus_mdct.sm, opus_syn.sm against the oracle's CELT synthesis (ref/opus/celt/mdct.zig
//! `backward`, decoder.zig `synthesis`; RFC 6716 4.3.7), on the podcast clip's mono CELT frames:
//! each frame's denormalised coefficients and decode_mem before the IMDCT staged, decode_mem
//! after the IMDCTs and SIG_SAT compared word for word.
const std = @import("std");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../opus_player.zig");
const syn = @import("../opus_syn.zig");
const pk = @import("opus_pkts.zig");
const twin = @import("opus_twin.zig");

const testing = std.testing;

const imdct_src =
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_syn.sm"
    \\.include "lib/opus_mdct.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        syn_imdct()
    \\        syn_clamp()
    \\        x17.halt
    \\
;

fn expectX(st: *h.emu.State, base: u32, want: []const twin.fx.Word, what: []const u8, f: usize) !void {
    for (want, 0..) |v, k| {
        const got = st.readX(base + @as(u32, @intCast(k))) orelse 0xDEAD;
        if (got != @as(u24, @bitCast(v))) {
            std.debug.print("{s}: frame {d} word {d}: got {d} want {d}\n", .{ what, f, k, @as(i24, @bitCast(@as(u24, @truncate(got)))), v });
            return error.TestExpectedEqual;
        }
    }
}

test "syn_imdct inverts the coefficients as the oracle" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, imdct_src);
    defer gpa.free(prog);
    std.debug.print("syn_imdct: {d} syllables\n", .{prog.len});
    const pkts = try pk.split(gpa, @embedFile("modes.pkts"));
    defer gpa.free(pkts);
    const fs = try twin.frames(gpa, pkts);
    defer gpa.free(fs);
    const s = try gpa.create(twin.Snap);
    defer gpa.destroy(s);
    const c = try gpa.create(twin.Celt);
    defer gpa.destroy(c);
    var worst: [2]u64 = .{ 0, 0 };
    for (fs, 0..) |f, fi| {
        c.* = f.before;
        var d = twin.range.Decoder.init(f.pkt[1..]);
        s.* = .{};
        twin.frame(c, &d, f.pkt.len - 1, 960, s);
        var st: h.emu.State = .{};
        defer st.deinit(gpa);
        try player.stage(&st, gpa);
        try h.putAllX(&st, gpa, map.at("DM"), &s.mem_shifted);
        try syn.stageFrame(&st, gpa, &s.freq, s.freq_e, s.transient, s.pf_pitch, s.pf_gain, s.pf_tapset);
        const cyc = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
        try testing.expect(st.halted);
        const k = @intFromBool(s.transient);
        worst[k] = @max(worst[k], cyc);
        try expectX(&st, map.at("DM"), &s.mem_imdct, "imdct", fi);
    }
    std.debug.print("syn_imdct: {d} frames, worst {d} bundles long, {d} transient\n", .{ fs.len, worst[0], worst[1] });
}

const deemph_src =
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_syn.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        syn_deemph()
    \\        x17.halt
    \\
;

test "syn_deemph de-emphasises into the slot as the oracle" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, deemph_src);
    defer gpa.free(prog);
    const pkts = try pk.split(gpa, @embedFile("modes.pkts"));
    defer gpa.free(pkts);
    const fs = try twin.frames(gpa, pkts);
    defer gpa.free(fs);
    const s = try gpa.create(twin.Snap);
    defer gpa.destroy(s);
    const c = try gpa.create(twin.Celt);
    defer gpa.destroy(c);
    var worst: u64 = 0;
    for (fs, 0..) |f, fi| {
        c.* = f.before;
        var d = twin.range.Decoder.init(f.pkt[1..]);
        s.* = .{};
        twin.frame(c, &d, f.pkt.len - 1, 960, s);
        var st: h.emu.State = .{};
        defer st.deinit(gpa);
        try player.stage(&st, gpa);
        try h.putAllX(&st, gpa, map.at("DM"), &s.mem_comb);
        try h.putX(&st, gpa, map.at("SX_DEM"), f.before.preemph_mem[0]);
        const cyc = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
        try testing.expect(st.halted);
        worst = @max(worst, cyc);
        for (s.pcm, 0..) |v, k| {
            const got = h.sx16(st.getY(map.at("OUT") + @as(u32, @intCast(k))));
            if (got != v) {
                std.debug.print("deemph: frame {d} sample {d}: got {d} want {d}\n", .{ fi, k, got, v });
                return error.TestExpectedEqual;
            }
        }
        try expectX(&st, map.at("SX_DEM"), &.{s.after.preemph_mem[0]}, "preemph_mem", fi);
    }
    std.debug.print("syn_deemph: worst {d} bundles\n", .{worst});
}
