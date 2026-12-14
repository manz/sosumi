//! dsp/lib/opus_alloc.sm against the twin (dsp/test/opus_twin.zig): per frame of the
//! podcast clip, the range decoder after the trim and the side information staged from the
//! twin's snapshot, then the bits, fine_quant, fine_priority per band, the balance, the coded
//! bands and the range decoder after the skip bits compared (RFC 6716 4.3.3; ref/opus/celt/
//! rate.zig).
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
    \\.include "lib/opus_alloc.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        cl_pin()
    \\        celt_alloc()
    \\        x17.halt
    \\.include "lib/opus_rds.sm"
    \\.include "lib/opus_cls.sm"
    \\
;

test "celt_alloc shares the bits as the twin" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, prog_src);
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
    var skipped: usize = 0;
    for (fs, 0..) |f, fi| {
        c.* = f.before;
        var d = twin.range.Decoder.init(f.pkt[1..]);
        s.* = .{};
        twin.frame(c, &d, f.pkt.len - 1, 960, s);
        var st: h.emu.State = .{};
        defer st.deinit(gpa);
        try player.stage(&st, gpa);
        try twin.stageRange(&st, gpa, f.pkt, 1, s.rd_trim);
        try side.stageFlags(&st, gpa, f, s, 3);
        for (0..21) |i| {
            const k: u32 = @intCast(i);
            try h.putY(&st, gpa, map.at("CB_CAP") + k, s.cap[i]);
            try h.putY(&st, gpa, map.at("CB_OFFS") + k, s.offsets[i]);
        }
        try h.putY(&st, gpa, map.at("CL_TRIM"), s.alloc_trim);
        try h.putX(&st, gpa, map.at("XC_BITS"), @intCast(s.alloc_bits));
        const n = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
        try testing.expect(st.halted);
        worst = @max(worst, n);
        errdefer std.debug.print("frame {d}\n", .{fi});
        const a = &s.alloc;
        try side.expectY(&st, map.at("CL_CODED"), a.coded_bands, "coded", 0);
        for (f.before.start..f.before.end) |i| {
            const k: u32 = @intCast(i);
            try side.expectY(&st, map.at("CB_PUL") + k, a.pulses[i], "bits", i);
            try side.expectY(&st, map.at("CB_FQ") + k, a.fine_quant[i], "fine_quant", i);
            try side.expectY(&st, map.at("CB_FP") + k, a.fine_priority[i], "fine_priority", i);
        }
        try testing.expectEqual(@as(u32, @as(u24, @bitCast(@as(i24, @intCast(a.balance))))), st.readX(map.at("XC_BAL")).?);
        try twin.expectRange(&st, s.rd_alloc);
        if (a.coded_bands < f.before.end) skipped += 1;
    }
    std.debug.print("celt_alloc: {d} frames, {d} with skipped bands, worst {d} bundles\n", .{ fs.len, skipped, worst });
}
