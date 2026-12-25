//! The music image (dsp/opus_player.zig Variant.music, lib/opus_music.sm, opus_mmain.sm): CELT
//! frames into an interleaved stereo slot, bit-exact against the twin decoding to two channels
//! (ref/opus/decoder.zig); SILK and hybrid packets are silence.
const std = @import("std");
const opus = @import("opus");
const player = @import("../opus_player.zig");
const pk = @import("opus_pkts.zig");
const report = @import("stats.zig").report;

const testing = std.testing;

/// The packet's mode from its TOC (RFC 6716 3.1): configs 16..31 are CELT.
fn isCelt(p: []const u8) bool {
    return p.len > 0 and p[0] >> 3 >= 16;
}

test "the music image plays CELT as the twin does to two channels, other modes as silence" {
    const gpa = testing.allocator;
    const prog = try player.variantSites(gpa, .music, null);
    defer gpa.free(prog);
    report("opus music image: {d} syllables\n", .{prog.len});
    inline for (.{ "celt_lm0.pkts", "celt_lm1.pkts", "celt_lm2.pkts", "modes.pkts", "celt_st24.pkts", "celt_st64.pkts", "celt_st128.pkts", "celt_stsm.pkts", "celt_stpan.pkts", "celt_stloud.pkts" }) |file| {
        const pkts = try pk.split(gpa, @embedFile(file));
        defer gpa.free(pkts);
        var twin = opus.decoder.Decoder.init(2);
        var mus = try player.Player.initFor(gpa, prog, .music);
        defer mus.deinit();
        // the two decoders' states part at the first packet the image does not decode
        var same_state = true;
        var decoded: usize = 0;
        var worst: u64 = 0;
        const start = mus.host.state.bundles_total;
        var pcm: [2 * 5760]i16 = undefined;
        for (pkts, 0..) |p, i| {
            errdefer std.debug.print("{s} packet {d}, toc {x}\n", .{ file, i, if (p.len > 0) p[0] else 0 });
            const n = try twin.decode(p, &pcm);
            const before = mus.host.state.bundles_total;
            const b = try mus.feed(gpa, p);
            worst = @max(worst, mus.host.state.bundles_total - before);
            try testing.expectEqual(2 * n, b.len);
            if (!isCelt(p)) {
                same_state = false;
                for (b) |v| try testing.expectEqual(@as(i16, 0), v);
            } else if (same_state) {
                try testing.expectEqualSlices(i16, pcm[0 .. 2 * n], b);
                decoded += 1;
            }
        }
        report("{s}: {d} packets exact, bundles a packet: mean {d}, worst {d}\n", .{ file, decoded, (mus.host.state.bundles_total - start) / pkts.len, worst });
        // modes.pkts opens on SILK: past it, only its silences are checked
        if (comptime std.mem.startsWith(u8, file, "celt_")) try testing.expectEqual(pkts.len, decoded);
    }
}
