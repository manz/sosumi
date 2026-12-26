//! dsp/lib/opus_side.sm against the twin (dsp/test/opus_twin.zig): per frame of modes.pkts,
//! the range decoder after the coarse energy and the frame's flags staged from the
//! twin's snapshot, then tf_res, spread, the caps, the boosts, the trim, the reserve and the
//! range decoder after them compared (RFC 6716 4.3.1, 4.3.3).
const std = @import("std");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../opus_player.zig");
const pk = @import("opus_pkts.zig");
const twin = @import("opus_twin.zig");
const report = @import("stats.zig").report;

const testing = std.testing;
const nb = 21;

pub const prog_src =
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_celt.sm"
    \\.include "lib/opus_side.sm"
    \\.include "lib/opus_podcast.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        cl_pin()
    \\        celt_side()
    \\        x17.halt
    \\.include "lib/opus_rds.sm"
    \\
;

/// The frame's Y scalars as the opening leaves them.
pub fn stageFlags(st: *h.emu.State, gpa: std.mem.Allocator, f: twin.Frame, s: *const twin.Snap, lm: u2) !void {
    const len: i32 = @intCast(f.pkt.len - 1);
    try h.putY(st, gpa, map.at("CL_LEN"), len);
    try h.putY(st, gpa, map.at("CL_TOT"), len * 8);
    try h.putY(st, gpa, map.at("CL_START"), @intCast(f.before.start));
    try h.putY(st, gpa, map.at("CL_END"), @intCast(f.before.end));
    try h.putY(st, gpa, map.at("CL_LM"), lm);
    try h.putY(st, gpa, map.at("CL_EBM"), @intCast(map.at("YT_EBM") - 1 + 32 * @as(u32, lm)));
    try h.putY(st, gpa, map.at("CL_SIL"), @intFromBool(s.silence));
    try h.putY(st, gpa, map.at("CL_TRANS"), @intFromBool(s.transient));
    try h.putY(st, gpa, map.at("CL_INTRA"), @intFromBool(s.intra));
}

pub fn expectY(st: *h.emu.State, at: u32, want: i32, what: []const u8, k: usize) !void {
    const got = h.sx16(st.getY(at));
    testing.expectEqual(want, got) catch |e| {
        std.debug.print("{s}[{d}]: got {d}, want {d}\n", .{ what, k, got, want });
        return e;
    };
}

test "celt_side decodes tf, spread, boosts and trim as the twin" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, prog_src);
    defer gpa.free(prog);
    const fs = try twin.allFrames(gpa);
    defer gpa.free(fs);
    const s = try gpa.create(twin.Snap);
    defer gpa.destroy(s);
    const c = try gpa.create(twin.Celt);
    defer gpa.destroy(c);
    var worst: u64 = 0;
    var boosted: usize = 0;
    for (fs, 0..) |f, fi| {
        c.* = f.before;
        var d = twin.range.Decoder.init(f.pkt[1..]);
        s.* = .{};
        twin.frame(c, &d, f.pkt.len - 1, f.n, s);
        var st: h.emu.State = .{};
        defer st.deinit(gpa);
        try player.stage(&st, gpa);
        try twin.stageRange(&st, gpa, f.pkt, 1, s.rd_coarse);
        try stageFlags(&st, gpa, f, s, f.lm);
        const n = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
        try testing.expect(st.halted);
        worst = @max(worst, n);
        errdefer std.debug.print("frame {d}\n", .{fi});
        for (f.before.start..f.before.end) |i| {
            const k: u32 = @intCast(i);
            try expectY(&st, map.at("CB_TF") + k, s.tf_res[i], "tf_res", i);
            try expectY(&st, map.at("CB_CAP") + k, s.cap[i], "cap", i);
            try expectY(&st, map.at("CB_OFFS") + k, s.offsets[i], "offsets", i);
            if (s.offsets[i] > 0) boosted += 1;
        }
        try expectY(&st, map.at("CL_SPREAD"), @intCast(s.spread), "spread", 0);
        try expectY(&st, map.at("CL_TRIM"), s.alloc_trim, "trim", 0);
        try expectY(&st, map.at("CL_ACRSV"), s.anti_collapse_rsv, "rsv", 0);
        try testing.expectEqual(@as(u32, @as(u24, @bitCast(@as(i24, @intCast(s.alloc_bits))))), st.readX(map.at("XC_BITS")).?);
        try twin.expectRange(&st, s.rd_trim);
    }
    report("celt_side: {d} frames, {d} boosted bands, worst {d} bundles\n", .{ fs.len, boosted, worst });
}
