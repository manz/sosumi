//! dsp/lib/opus_celt.sm's frame opening against the oracle (ref/opus/celt/decoder.zig to
//! the coarse energy, energy.zig unquantCoarse): the CELT-only frames of modes.pkts,
//! each from the oracle's energies before it (RFC 6716 4.3, 4.3.2.1).
const std = @import("std");
const opus = @import("opus");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../opus_player.zig");
const pk = @import("opus_pkts.zig");
const report = @import("stats.zig").report;

const range = opus.range;
const t = opus.celt.tables;
const energy = opus.celt.energy;
const fx = opus.fx;
const testing = std.testing;
const nb = 21;

const prog_src =
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_celt.sm"
    \\.include "lib/opus_podcast.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        cl_pin()
    \\        subcall(rd_init_sub)
    \\        celt_front()
    \\        x17.halt
    \\.include "lib/opus_rds.sm"
    \\
;

/// What the opening decodes: the oracle's own steps, restated.
const Front = struct {
    silence: bool = false,
    pitch: i32 = 0,
    gain: i32 = 0,
    tapset: u32 = 0,
    transient: bool = false,
    intra: bool = false,
};

fn front(dec: *range.Decoder, len: usize, old: *energy.Bands, lm: u2) Front {
    var f: Front = .{};
    for (0..nb) |i| old[i] = @max(old[i], old[nb + i]);
    const total: i32 = @intCast(len * 8);
    var tell = dec.tell();
    if (tell >= total) {
        f.silence = true;
    } else if (tell == 1) f.silence = dec.bitLogp(15);
    if (f.silence) {
        tell = total;
        dec.nbits_total += tell - dec.tell();
    }
    if (tell + 16 <= total) {
        if (dec.bitLogp(1)) {
            const octave: u5 = @intCast(dec.uint(6));
            f.pitch = (@as(i32, 16) << octave) + @as(i32, @intCast(dec.bits(4 + octave))) - 1;
            const qg: i32 = @intCast(dec.bits(3));
            if (dec.tell() + 2 <= total) f.tapset = dec.icdf(&t.tapset_icdf, 2);
            f.gain = 3072 * (qg + 1);
        }
        tell = dec.tell();
    }
    if (lm > 0 and tell + 3 <= total) {
        f.transient = dec.bitLogp(3);
        tell = dec.tell();
    }
    f.intra = if (tell + 3 <= total) dec.bitLogp(3) else false;
    energy.unquantCoarse(0, nb, old, f.intra, dec, 1, lm);
    return f;
}

test "celt_front decodes the oracle's flags and coarse energies" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, prog_src);
    defer gpa.free(prog);
    var frames: usize = 0;
    var intra: usize = 0;
    var pf: usize = 0;
    inline for (.{ "modes.pkts", "celt_lm0.pkts", "celt_lm1.pkts", "celt_lm2.pkts" }) |file| {
        const pkts = try pk.split(gpa, @embedFile(file));
        defer gpa.free(pkts);
        const dec = try gpa.create(opus.decoder.Decoder);
        defer gpa.destroy(dec);
        dec.* = opus.decoder.Decoder.init(1);
        var pcm: [opus.decoder.max_frame * 2]i16 = undefined;
        for (pkts) |p| {
            const toc = opus.packet.Toc.parse(p[0]);
            if (toc.mode == .celt and p[0] & 3 == 0) {
                const lm: u2 = switch (toc.frame_size) {
                    120 => 0,
                    240 => 1,
                    480 => 2,
                    else => 3,
                };
                const frame = p[1..];
                var old = dec.celt.old_ebands;
                var st: h.emu.State = .{};
                defer st.deinit(gpa);
                try player.stage(&st, gpa);
                var j: usize = 0;
                while (j < p.len) : (j += 2) {
                    const lo: i32 = if (j + 1 < p.len) p[j + 1] else 0;
                    try h.putY(&st, gpa, map.at("PKT") + @as(u32, @intCast(j / 2)), @as(i32, p[j]) << 8 | lo);
                }
                try h.putX(&st, gpa, map.at("RS_FB"), 1);
                try h.putX(&st, gpa, map.at("RS_STOR"), @intCast(frame.len));
                for (old, 0..) |e, i| try h.putX(&st, gpa, map.at("EB_OLD") + @as(u32, @intCast(i)), e);
                try h.putY(&st, gpa, map.at("CL_LEN"), @intCast(frame.len));
                try h.putY(&st, gpa, map.at("CL_START"), 0);
                try h.putY(&st, gpa, map.at("CL_END"), nb);
                try h.putY(&st, gpa, map.at("CL_LM"), lm);

                var rd = range.Decoder.init(frame);
                const want = front(&rd, frame.len, &old, lm);
                _ = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
                try testing.expect(st.halted);

                try testing.expectEqual(@as(i32, @intFromBool(want.silence)), h.sx16(st.getY(map.at("CL_SIL"))));
                try testing.expectEqual(want.pitch, h.sx16(st.getY(map.at("CL_PFP"))));
                try testing.expectEqual(want.gain, h.sx16(st.getY(map.at("CL_PFG"))));
                try testing.expectEqual(@as(i32, @intCast(want.tapset)), h.sx16(st.getY(map.at("CL_PFT"))));
                try testing.expectEqual(@as(i32, @intFromBool(want.transient)), h.sx16(st.getY(map.at("CL_TRANS"))));
                try testing.expectEqual(@as(i32, @intFromBool(want.intra)), h.sx16(st.getY(map.at("CL_INTRA"))));
                for (0..nb) |i| {
                    const got: u32 = st.readX(map.at("EB_OLD") + @as(u32, @intCast(i))) orelse 0xDEAD;
                    testing.expectEqual(@as(u32, @as(u24, @bitCast(old[i]))), got) catch |e| {
                        std.debug.print("frame {d} band {d}\n", .{ frames, i });
                        return e;
                    };
                }
                const rng = (st.readX(map.at("RS_RH")).? << 15) + st.readX(map.at("RS_RL")).?;
                try testing.expectEqual(rd.rng, rng);
                frames += 1;
                if (want.intra) intra += 1;
                if (want.pitch != 0) pf += 1;
            }
            _ = try dec.decode(p, &pcm);
        }
    }
    try testing.expect(frames > 50);
    try testing.expect(pf > 10);
    _ = fx;
    report("celt_front: {d} frames, {d} intra, {d} post-filtered\n", .{ frames, intra, pf });
}

test "opus_packet decodes a mono CELT frame to its PCM" {
    const twin = @import("opus_twin.zig");
    const side = @import("opus_side.zig");
    const gpa = testing.allocator;
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    try player.program(&src.writer, "lib", .podcast);
    const prog = try h.assemble(gpa, src.written());
    defer gpa.free(prog);
    const fs = try twin.allFrames(gpa);
    defer gpa.free(fs);
    const s = try gpa.create(twin.Snap);
    defer gpa.destroy(s);
    const c = try gpa.create(twin.Celt);
    defer gpa.destroy(c);
    var st: h.emu.State = .{ .map = player.monoTable() };
    defer st.deinit(gpa);
    try player.stage(&st, gpa);
    try h.putY(&st, gpa, map.at("OPUS_ON"), 0);
    var worst: [4]u64 = @splat(0);
    for (fs, 0..) |f, fi| {
        errdefer std.debug.print("frame {d} (LM {d})\n", .{ fi, f.lm });
        c.* = f.before;
        var d = range.Decoder.init(f.pkt[1..]);
        s.* = .{};
        twin.frame(c, &d, f.pkt.len - 1, f.n, s);
        try twin.stageCelt(&st, gpa, &f.before);
        try @import("../opus_syn.zig").stageState(&st, gpa, &f.before);
        try st.hostPutY(gpa, player.host_len, @intCast(f.pkt.len));
        try h.stagePacket(gpa, &st, f.pkt);
        const n = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
        try testing.expect(st.halted);
        worst[f.lm] = @max(worst[f.lm], n);
        try testing.expectEqual(@as(u32, 4), st.getY(map.at("OPK_ST")).?);
        try testing.expectEqual(s.pf_pitch, h.sx16(st.getY(map.at("CL_PFP"))));
        try testing.expectEqual(@as(i32, @intFromBool(s.intra)), h.sx16(st.getY(map.at("CL_INTRA"))));
        try testing.expectEqual(@as(i32, @intCast(s.spread)), h.sx16(st.getY(map.at("CL_SPREAD"))));
        try side.expectY(&st, map.at("CL_CODED"), s.alloc.coded_bands, "coded", 0);
        try twin.expectRange(&st, s.rd_final);
        for (0..f.n) |j| try testing.expectEqual(w24(s.freq[j]), st.readX(map.at("XS") + @as(u32, @intCast(j))).?);
        try testing.expectEqual(w24(s.freq_e), st.readX(map.at("XD_E")).?);
        // the state after: energies, their history, the next frame's seed
        for (0..2 * nb) |i| {
            const k: u32 = @intCast(i);
            try testing.expectEqual(w24(s.after.old_ebands[i]), st.readX(map.at("EB_OLD") + k).?);
            try testing.expectEqual(w24(s.after.old_loge[i]), st.readX(map.at("EB_LOGE") + k).?);
            try testing.expectEqual(w24(s.after.old_loge2[i]), st.readX(map.at("EB_LOGE2") + k).?);
        }
        try testing.expectEqual(s.after.rng, (st.readX(map.at("XQ_SH")).? << 16) | st.readX(map.at("XQ_SL")).?);
        // the old period compared raised to 15, the only way the comb reads it (the oracle
        // raises it in its state on LM 0, sm1 at the comb)
        const pf0 = h.sx16(st.getY(map.at("PF")));
        try h.putY(&st, gpa, map.at("PF"), @max(pf0, 15));
        const pf = [_]i32{ @max(s.after.postfilter_period_old, 15), s.after.postfilter_gain_old, @intCast(s.after.postfilter_tapset_old), s.after.postfilter_period, s.after.postfilter_gain, @intCast(s.after.postfilter_tapset) };
        for (pf, 0..) |v, k| try testing.expectEqual(v, h.sx16(st.getY(map.at("PF") + @as(u32, @intCast(k)))));
        try testing.expectEqual(w24(s.after.preemph_mem[0]), st.readX(map.at("SX_DEM")).?);
        for (s.pcm[0..f.n], 0..) |v, j| try testing.expectEqual(@as(i32, v), h.sx16(st.getY(map.at("OUT") + @as(u32, @intCast(j)))));
    }
    report("opus_packet celt: {d} frames, worst bundles by LM {any}, {d} syllables\n", .{ fs.len, worst, prog.len });
}

fn w24(v: i32) u32 {
    return @as(u24, @bitCast(@as(i24, @intCast(v))));
}
