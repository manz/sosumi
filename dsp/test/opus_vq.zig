//! dsp/lib/opus_vq.sm's pvq_unquant against the oracle's vq.unquant (ref/opus/celt/vq.zig;
//! RFC 6716 4.3.4.2, 4.3.4.3), then pvq_rot (exp_rotation) at every spread: band shapes of
//! many (n, k, B, gain, spread) from range decoders on modes.pkts's packets, chained; the shape, the
//! collapse mask and the range decoder after compared.
const std = @import("std");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../opus_player.zig");
const pk = @import("opus_pkts.zig");
const twin = @import("opus_twin.zig");
const pvq = @import("opus_pvq.zig");
const report = @import("stats.zig").report;

const testing = std.testing;

const prog_src =
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_celt.sm"
    \\.include "lib/opus_pvq.sm"
    \\.include "lib/opus_vq.sm"
    \\.include "lib/opus_podcast.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        pvq_unquant()
    \\        pvq_rot()
    \\        x17.halt
    \\.include "lib/opus_rds.sm"
    \\.include "lib/opus_cls.sm"
    \\
;

fn sw(v: i32) u32 {
    return @as(u24, @bitCast(@as(i24, @intCast(v))));
}

test "pvq_unquant shapes a band as the oracle" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, prog_src);
    defer gpa.free(prog);
    const pkts = try pk.split(gpa, @embedFile("modes.pkts"));
    defer gpa.free(pkts);
    var prng = std.Random.DefaultPrng.init(4342);
    const r = prng.random();
    const ns = [_]usize{ 2, 3, 4, 6, 8, 12, 16, 18, 24, 32, 36, 48, 64, 72, 96, 144, 176 };
    var cases: usize = 0;
    var worst: u64 = 0;
    for (pkts) |p| {
        if (p.len < 40) continue;
        var d = twin.range.Decoder.init(p[1..]);
        for (0..8) |_| {
            var n: usize = 0;
            var k: usize = 0;
            while (true) {
                n = ns[r.uintLessThan(usize, ns.len)];
                k = 1 + r.uintLessThan(usize, if (n > 14) 13 else 128);
                if (pvq.valid(n, k)) break;
            }
            var b: usize = @as(usize, 1) << r.uintLessThan(u3, 4);
            while (n % b != 0) b >>= 1;
            const spread = r.uintLessThan(u32, 4);
            const gain: twin.fx.Word = @intCast(1 + r.uintLessThan(u32, 32767));
            var st: h.emu.State = .{};
            defer st.deinit(gpa);
            try player.stage(&st, gpa);
            try twin.stageRange(&st, gpa, p, 1, d);
            const xa = map.at("XS") + 40;
            try h.putY(&st, gpa, map.at("PV_K"), @intCast(k));
            try h.putY(&st, gpa, map.at("PV_N"), @intCast(n));
            try h.putY(&st, gpa, map.at("PV_B"), @intCast(b));
            try h.putY(&st, gpa, map.at("PV_G"), gain);
            try h.putY(&st, gpa, map.at("PV_XA"), @intCast(xa));
            try h.putY(&st, gpa, map.at("PV_SPR"), @intCast(spread));
            var x: [176]twin.fx.Word = undefined;
            const cm = twin.vq.unquant(x[0..n], k, spread, b, &d, gain);
            const cyc = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
            try testing.expect(st.halted);
            worst = @max(worst, cyc);
            errdefer std.debug.print("case {d}: n {d} k {d} b {d} gain {d} spread {d}\n", .{ cases, n, k, b, gain, spread });
            for (0..n) |j| try testing.expectEqual(sw(x[j]), st.readX(xa + @as(u32, @intCast(j))) orelse 0xDEAD);
            try testing.expectEqual(cm, st.getY(map.at("PV_CM")) orelse 0xDEAD);
            try twin.expectRange(&st, d);
            cases += 1;
            if (d.tell() + 64 > 8 * @as(i32, @intCast(p.len - 1))) break;
        }
    }
    report("pvq_unquant: {d} bands, worst {d} bundles\n", .{ cases, worst });
}
