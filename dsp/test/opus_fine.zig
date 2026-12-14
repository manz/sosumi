//! dsp/lib/opus_fine.sm against the twin (dsp/test/opus_twin.zig): per frame of the podcast
//! clip, the fine energies from the range decoder after the allocation, then (from the twin's
//! state after the shapes) the anti-collapse bit and the final energies (RFC 6716 4.3.2.2,
//! 4.3.2.3; ref/opus/celt/energy.zig).
const std = @import("std");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../opus_player.zig");
const pk = @import("opus_pkts.zig");
const twin = @import("opus_twin.zig");
const side = @import("opus_side.zig");

const testing = std.testing;

fn progSrc(comptime stage: []const u8) []const u8 {
    return
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_celt.sm"
    \\.include "lib/opus_fine.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        cl_pin()
    \\
    ++ "        " ++ stage ++ "()\n" ++
        \\        x17.halt
        \\.include "lib/opus_rds.sm"
        \\
    ;
}

fn stageBands(st: *h.emu.State, gpa: std.mem.Allocator, s: *const twin.Snap, old: *const twin.energy.Bands) !void {
    for (0..21) |i| {
        const k: u32 = @intCast(i);
        try h.putY(st, gpa, map.at("CB_FQ") + k, s.alloc.fine_quant[i]);
        try h.putY(st, gpa, map.at("CB_FP") + k, s.alloc.fine_priority[i]);
        try h.putX(st, gpa, map.at("EB_OLD") + k, old[i]);
    }
}

fn expectBands(st: *h.emu.State, want: *const twin.energy.Bands, f: twin.Frame) !void {
    for (f.before.start..f.before.end) |i| {
        const got = st.readX(map.at("EB_OLD") + @as(u32, @intCast(i))) orelse 0xDEAD;
        testing.expectEqual(@as(u32, @as(u24, @bitCast(@as(i24, @intCast(want[i]))))), got) catch |e| {
            std.debug.print("band {d}\n", .{i});
            return e;
        };
    }
}

test "celt_fine and celt_final refine the energies as the twin" {
    const gpa = testing.allocator;
    const fine = try h.assemble(gpa, progSrc("celt_fine"));
    defer gpa.free(fine);
    const final = try h.assemble(gpa, progSrc("celt_final"));
    defer gpa.free(final);
    const pkts = try pk.split(gpa, @embedFile("modes.pkts"));
    defer gpa.free(pkts);
    const fs = try twin.frames(gpa, pkts);
    defer gpa.free(fs);
    const s = try gpa.create(twin.Snap);
    defer gpa.destroy(s);
    const c = try gpa.create(twin.Celt);
    defer gpa.destroy(c);
    var worst: [2]u64 = .{ 0, 0 };
    var ac: usize = 0;
    for (fs, 0..) |f, fi| {
        c.* = f.before;
        var d = twin.range.Decoder.init(f.pkt[1..]);
        s.* = .{};
        twin.frame(c, &d, f.pkt.len - 1, 960, s);
        errdefer std.debug.print("frame {d}\n", .{fi});
        for ([2][]const u32{ fine, final }, 0..) |prog, k| {
            var st: h.emu.State = .{};
            defer st.deinit(gpa);
            try player.stage(&st, gpa);
            try side.stageFlags(&st, gpa, f, s, 3);
            try h.putY(&st, gpa, map.at("CL_ACRSV"), s.anti_collapse_rsv);
            if (k == 0) {
                try twin.stageRange(&st, gpa, f.pkt, 1, s.rd_alloc);
                try stageBands(&st, gpa, s, &s.old_coarse);
            } else {
                try twin.stageRange(&st, gpa, f.pkt, 1, s.rd_bands);
                try stageBands(&st, gpa, s, &s.old_fine);
            }
            const n = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
            try testing.expect(st.halted);
            worst[k] = @max(worst[k], n);
            if (k == 0) {
                try expectBands(&st, &s.old_fine, f);
                try twin.expectRange(&st, s.rd_fine);
            } else {
                try side.expectY(&st, map.at("CL_ACON"), @intFromBool(s.anti_collapse_on), "anti_collapse_on", 0);
                try expectBands(&st, &s.old_final, f);
                try twin.expectRange(&st, s.rd_final);
            }
        }
        if (s.anti_collapse_on) ac += 1;
    }
    std.debug.print("celt_fine: {d} frames, {d} anti-collapse, worst {d} + {d} bundles\n", .{ fs.len, ac, worst[0], worst[1] });
}
