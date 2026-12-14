//! dsp/lib/opus_bands.sm's celt_bands (quant_all_bands, mono decoder side) against the twin
//! (dsp/test/opus_twin.zig; ref/opus/celt/bands.zig quantAll, RFC 6716 4.3.4): per frame of
//! the podcast clip, from the range decoder after the fine energies, the shapes, the collapse
//! masks, the folding seed and the range decoder after.
const std = @import("std");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../opus_player.zig");
const pk = @import("opus_pkts.zig");
const twin = @import("opus_twin.zig");
const side = @import("opus_side.zig");

const testing = std.testing;

const prog_src =
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_celt.sm"
    \\.include "lib/opus_pvq.sm"
    \\.include "lib/opus_vq.sm"
    \\.include "lib/opus_bands.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        cl_pin()
    \\        celt_bands()
    \\        x17.halt
    \\.include "lib/opus_rds.sm"
    \\.include "lib/opus_cls.sm"
    \\.include "lib/opus_bls.sm"
    \\
;

fn sw(v: i32) u32 {
    return @as(u24, @bitCast(@as(i24, @intCast(v))));
}

/// Stages what celt_bands reads after celt_fine: the flags, spread, tf_res, the allocation, the
/// seed (the frame's rng before), zeroed shapes and folding copy.
pub fn stageBands(st: *h.emu.State, gpa: std.mem.Allocator, f: twin.Frame, s: *const twin.Snap) !void {
    try side.stageFlags(st, gpa, f, s, 3);
    try h.putY(st, gpa, map.at("CL_ACRSV"), s.anti_collapse_rsv);
    try h.putY(st, gpa, map.at("CL_SPREAD"), @intCast(s.spread));
    try h.putY(st, gpa, map.at("CL_CODED"), s.alloc.coded_bands);
    try h.putX(st, gpa, map.at("XC_BAL"), @intCast(s.alloc.balance));
    for (0..21) |i| {
        const k: u32 = @intCast(i);
        try h.putY(st, gpa, map.at("CB_TF") + k, s.tf_res[i]);
        try h.putY(st, gpa, map.at("CB_PUL") + k, s.alloc.pulses[i]);
    }
    try h.putX(st, gpa, map.at("XQ_SH"), @intCast(f.before.rng >> 16));
    try h.putX(st, gpa, map.at("XQ_SL"), @intCast(f.before.rng & 0xFFFF));
    for (0..960) |j| try h.putX(st, gpa, map.at("XS") + @as(u32, @intCast(j)), 0);
    for (0..624) |j| try h.putX(st, gpa, map.at("XNORM") + @as(u32, @intCast(j)), 0);
}

test "celt_bands decodes the shapes as the twin" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, prog_src);
    defer gpa.free(prog);
    const bare_src = comptime blk: {
        const a = std.mem.indexOf(u8, prog_src, "        celt_bands()\n").?;
        const tail = "        celt_bands()\n".len;
        const z = std.mem.indexOf(u8, prog_src, ".include \"lib/opus_bls.sm\"\n").?;
        break :blk prog_src[0..a] ++ prog_src[a + tail .. z];
    };
    const bare = try h.assemble(gpa, bare_src);
    defer gpa.free(bare);
    const pkts = try pk.split(gpa, @embedFile("modes.pkts"));
    defer gpa.free(pkts);
    const fs = try twin.frames(gpa, pkts);
    defer gpa.free(fs);
    const s = try gpa.create(twin.Snap);
    defer gpa.destroy(s);
    const c = try gpa.create(twin.Celt);
    defer gpa.destroy(c);
    var worst: u64 = 0;
    const eb = twin.t.ebands;
    for (fs, 0..) |f, fi| {
        c.* = f.before;
        var d = twin.range.Decoder.init(f.pkt[1..]);
        s.* = .{};
        twin.frame(c, &d, f.pkt.len - 1, 960, s);
        if (s.silence) continue;
        errdefer std.debug.print("frame {d}\n", .{fi});
        var st: h.emu.State = .{};
        defer st.deinit(gpa);
        try player.stage(&st, gpa);
        try twin.stageRange(&st, gpa, f.pkt, 1, s.rd_fine);
        try stageBands(&st, gpa, f, s);
        const n = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
        try testing.expect(st.halted);
        worst = @max(worst, n);
        for (f.before.start..f.before.end) |i| {
            const got = st.getY(map.at("CB_CM") + @as(u32, @intCast(i))) orelse 0xDEAD;
            testing.expectEqual(@as(u32, s.collapse_masks[i]), got) catch |e| {
                std.debug.print("collapse mask {d}\n", .{i});
                return e;
            };
        }
        const lo: usize = 8 * @as(usize, @intCast(eb[f.before.start]));
        const hi: usize = 8 * @as(usize, @intCast(eb[f.before.end]));
        for (lo..hi) |j| {
            const got = st.readX(map.at("XS") + @as(u32, @intCast(j))) orelse 0xDEAD;
            testing.expectEqual(sw(s.x[j]), got) catch |e| {
                std.debug.print("x[{d}]\n", .{j});
                return e;
            };
        }
        const seed = (st.readX(map.at("XQ_SH")).? << 16) | st.readX(map.at("XQ_SL")).?;
        try testing.expectEqual(s.seed, seed);
        try twin.expectRange(&st, s.rd_bands);
    }
    std.debug.print("celt_bands: {d} frames, worst {d} bundles, {d} syllables with its leaves\n", .{ fs.len, worst, prog.len - bare.len });
}
