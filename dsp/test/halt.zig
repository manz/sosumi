//! What runs after a decoder's halt. The halt's two shadow bundles execute (x17 handbook ch. 9)
//! and P keeps the last image's code past a shorter one's end, so a decoder must reach nothing
//! there (specs/opus.md, "Host contract": the stereo image hung after a podcast).
const std = @import("std");
const player = @import("../player.zig");
const h = @import("../harness.zig");
const image = @import("image");

const testing = std.testing;
const Codec = enum { aac, mp3, alac, opus, opus_music };

const Image = @typeInfo(@typeInfo(@TypeOf(image.parse)).@"fn".return_type.?).error_union.payload;

fn parsed(gpa: std.mem.Allocator, c: Codec) !Image {
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    const w = &src.writer;
    switch (c) {
        .aac => try player.aac.imageSource(gpa, w, "lib", 4, 2),
        .mp3 => try player.mp3.imageSource(gpa, w, "lib"),
        .alac => try player.imageSource(gpa, w, "lib"),
        .opus => try player.opus.imageSource(gpa, w, "lib", .podcast),
        .opus_music => try player.opus.imageSource(gpa, w, "lib", .music),
    }
    var prog = try h.assembleImage(gpa, src.written());
    defer prog.deinit();
    const bytes = try image.write(gpa, &prog);
    defer gpa.free(bytes);
    return image.parse(gpa, bytes);
}

fn place(p: []u32, img: anytype) void {
    for (img.sections) |sec| if (sec.pass == image.decoder_pass and sec.kind == .p) image.placeRows(p, sec);
}

test "both bundles after a decoder's halt lie inside its image" {
    const gpa = testing.allocator;
    const halt = try h.assemble(gpa, "        x17.halt\n");
    defer gpa.free(halt);
    const p = try gpa.alloc(u32, 0x4000);
    defer gpa.free(p);
    const ran = try gpa.alloc(u64, p.len);
    defer gpa.free(ran);
    var bad: usize = 0;
    for (std.enums.values(Codec)) |c| {
        var img = try parsed(gpa, c);
        defer img.deinit(gpa);
        const unloaded = 0xFFFFFFFF;
        @memset(p, unloaded);
        place(p, img);
        const q = std.mem.lastIndexOf(u32, p, halt[0..3]) orelse return error.NoHalt;
        const end = std.mem.indexOfScalarPos(u32, p, q, unloaded) orelse p.len;
        // the last bundle to start is the second shadow; none is longer than 7 syllables
        @memset(p[end..], 0);
        @memset(ran, 0);
        var st: h.emu.State = .{};
        defer st.deinit(gpa);
        st.profile = ran;
        _ = try h.emu.runFrom(gpa, &st, p, q, 16);
        try testing.expect(st.halted);
        const last = std.mem.lastIndexOfNone(u64, ran, &.{0}).?;
        if (last <= q or last + 7 > end) {
            std.debug.print("{s}: halt at q {d}, second shadow at q {d}, image ends at q {d}\n", .{ @tagName(c), q, last, end });
            bad += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}
