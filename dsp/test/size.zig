//! aac_packet's size against program memory: P is 4 lanes x 0x1000 rows, and pass 2 loads at row
//! 0x40 (x17 handbook §11), so 16128 syllables (docs/aac-mode0.md).
const std = @import("std");
const h = @import("../harness.zig");

const budget = 0x4000 - 4 * 0x40;

test "aac_packet fits program memory" {
    const gpa = std.testing.allocator;
    const prog = try h.assemble(gpa,
        \\.include "lib/bits.sm"
        \\.include "lib/mem.sm"
        \\.include "lib/huffman.sm"
        \\.include "lib/sections.sm"
        \\.include "lib/dequant.sm"
        \\.include "lib/stereo.sm"
        \\.include "lib/pns.sm"
        \\.include "lib/tns.sm"
        \\.include "lib/imdct.sm"
        \\.include "lib/window.sm"
        \\.include "lib/ring.sm"
        \\.include "lib/aac.sm"
        \\dsp_entry:
        \\        bits_init()
        \\        aac_packet()
        \\        x17.halt
        \\.include "lib/winsubs.sm"
        \\.include "lib/stsubs.sm"
        \\.include "lib/dqsub.sm"
        \\
    );
    defer gpa.free(prog);
    std.testing.expect(prog.len <= budget) catch |e| {
        std.log.err("aac_packet: {d} syllables", .{prog.len});
        return e;
    };
}

test "opus_packet fits program memory" {
    const gpa = std.testing.allocator;
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    const player = @import("../opus_player.zig");
    try player.program(&src.writer, "lib");
    const prog = try h.assemble(gpa, src.written());
    defer gpa.free(prog);
    // the main code below the far rows (dsp/opus_player.zig map_lines), the far code from them
    const far_q = 4 * player.far_row;
    var low: usize = @min(prog.len, far_q);
    while (low > 0 and prog[low - 1] == 0) low -= 1;
    const far = prog.len -| far_q;
    std.testing.expect(low <= budget and far <= player.far_len) catch |e| {
        std.log.err("opus_packet: {d} syllables low, {d} far", .{ low, far });
        return e;
    };
}
