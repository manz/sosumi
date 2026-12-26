//! dsp/lib/opus_pvq.sm's pvq_cwrs against the oracle's cwrs.decode (ref/opus/celt/cwrs.zig;
//! RFC 6716 4.3.4.2): codewords of many (n, k) read from range decoders on modes.pkts's
//! packets, each case starting where the one before left the decoder; the pulses and rng,
//! val and the cursors after compared.
const std = @import("std");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../opus_player.zig");
const pk = @import("opus_pkts.zig");
const twin = @import("opus_twin.zig");
const cwrs = @import("opus").celt.cwrs;
const report = @import("stats.zig").report;
const t = twin.t;

const testing = std.testing;

const prog_src =
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_celt.sm"
    \\.include "lib/opus_pvq.sm"
    \\.include "lib/opus_podcast.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        lde e6, #PV_K
    \\        ldy s10, e6
    \\        lde e6, #PV_N
    \\        ldy s11, e6
    \\        x03.agu A9, A0, #XIY, #0, A0
    \\        pvq_cwrs()
    \\        x17.halt
    \\.include "lib/opus_rds.sm"
    \\.include "lib/opus_cls.sm"
    \\
;

fn rowLen(a: usize) usize {
    const end: usize = if (a < 14) t.pvq_u_row[a + 1] else t.pvq_u_data.len;
    return end - t.pvq_u_row[a];
}

/// U(n, k + 1) is in the table (so every U cwrsi fetches from (n, k) is), and V(n, k) < 2^32.
pub fn valid(n: usize, k: usize) bool {
    const lo = @min(n, k + 1);
    if (lo > 14 or @max(n, k + 1) >= rowLen(lo)) return false;
    const v = @as(u64, t.pvqU(n, k)) + t.pvqU(n, k + 1);
    return v < (1 << 32);
}

test "pvq_cwrs decodes codewords as the oracle" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, prog_src);
    defer gpa.free(prog);
    const pkts = try pk.split(gpa, @embedFile("modes.pkts"));
    defer gpa.free(pkts);
    var prng = std.Random.DefaultPrng.init(6716);
    const r = prng.random();
    const ns = [_]usize{ 2, 3, 4, 5, 6, 7, 8, 9, 12, 14, 16, 18, 24, 32, 36, 48, 64, 72, 96, 144, 176 };
    var cases: usize = 0;
    var worst: u64 = 0;
    for (pkts) |p| {
        if (p.len < 40) continue;
        var d = twin.range.Decoder.init(p[1..]);
        for (0..12) |_| {
            var n: usize = 0;
            var k: usize = 0;
            while (true) {
                n = ns[r.uintLessThan(usize, ns.len)];
                k = 1 + r.uintLessThan(usize, if (n > 14) 13 else 128);
                if (valid(n, k)) break;
            }
            var st: h.emu.State = .{};
            defer st.deinit(gpa);
            try player.stage(&st, gpa);
            try twin.stageRange(&st, gpa, p, 1, d);
            try h.putY(&st, gpa, map.at("PV_K"), @intCast(k));
            try h.putY(&st, gpa, map.at("PV_N"), @intCast(n));
            var y: [176]i32 = undefined;
            _ = cwrs.decode(y[0..n], k, &d);
            const cyc = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 24);
            try testing.expect(st.halted);
            worst = @max(worst, cyc);
            errdefer std.debug.print("case {d}: n {d} k {d}\n", .{ cases, n, k });
            for (0..n) |j| {
                const got = st.readX(map.at("XIY") + @as(u32, @intCast(j))) orelse 0xDEAD;
                try testing.expectEqual(@as(u32, @as(u24, @bitCast(@as(i24, @intCast(y[j]))))), got);
            }
            try twin.expectRange(&st, d);
            cases += 1;
            if (d.tell() + 64 > 8 * @as(i32, @intCast(p.len - 1))) break;
        }
    }
    report("pvq_cwrs: {d} codewords, worst {d} bundles\n", .{ cases, worst });
}
