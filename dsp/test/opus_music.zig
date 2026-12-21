//! The music image (dsp/opus_player.zig Variant.music, lib/opus_music.sm): CELT only. Its
//! CELT streams play as the podcast image plays them; SILK and hybrid frames are silence.
const std = @import("std");
const player = @import("../opus_player.zig");
const pk = @import("opus_pkts.zig");

const testing = std.testing;

/// The packet's mode from its TOC (RFC 6716 3.1): configs 16..31 are CELT.
fn isCelt(p: []const u8) bool {
    return p.len > 0 and p[0] >> 3 >= 16;
}

test "the music image plays CELT as the podcast image and other modes as silence" {
    const gpa = testing.allocator;
    const pod_prog = try player.variantSites(gpa, .podcast, null);
    defer gpa.free(pod_prog);
    const mus_prog = try player.variantSites(gpa, .music, null);
    defer gpa.free(mus_prog);
    std.debug.print("opus music image: {d} syllables (podcast {d})\n", .{ mus_prog.len, pod_prog.len });
    inline for (.{ "celt_lm0.pkts", "celt_lm1.pkts", "celt_lm2.pkts", "modes.pkts" }) |file| {
        const pkts = try pk.split(gpa, @embedFile(file));
        defer gpa.free(pkts);
        var pod = try player.Player.init(gpa, pod_prog);
        defer pod.deinit();
        var mus = try player.Player.initFor(gpa, mus_prog, .music);
        defer mus.deinit();
        // the two decoders' CELT states part at the first SILK or hybrid packet
        var same_state = true;
        var celt: usize = 0;
        for (pkts, 0..) |p, i| {
            errdefer std.debug.print("{s} packet {d}, toc {x}\n", .{ file, i, if (p.len > 0) p[0] else 0 });
            const a = try gpa.dupe(i16, try pod.feed(gpa, p));
            defer gpa.free(a);
            const b = try mus.feed(gpa, p);
            try testing.expectEqual(a.len, b.len);
            if (!isCelt(p)) {
                same_state = false;
                for (b) |v| try testing.expectEqual(@as(i16, 0), v);
            } else if (same_state) {
                try testing.expectEqualSlices(i16, a, b);
                celt += 1;
            }
        }
        // modes.pkts opens on SILK: past it, only its silences are checked
        if (comptime !std.mem.eql(u8, file, "modes.pkts")) try testing.expectEqual(pkts.len, celt);
    }
}
