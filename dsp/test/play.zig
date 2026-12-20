//! The x17 images through x17's host model in the device's flow (x17 src/play.zig with
//! configure_arm): configure arms the decoder once (fact 945), then each packet goes in as the
//! host feeds it, and the PCM the host takes from the ring must be the twin's from packet 0.
const std = @import("std");
const ref = @import("ref");
const play = @import("play");
const image = @import("image");
const host = @import("host");
const h = @import("../harness.zig");
const aac = @import("../aac_player.zig");
const mp3 = @import("../mp3_player.zig");
const alac = @import("../player.zig");

const testing = std.testing;

/// The image `src` assembles to, played over `pkts` configure-armed; the host's PCM, owned.
fn playImage(gpa: std.mem.Allocator, src: []const u8, pkts: []const []const u8, y_writes: []const host.Param) ![]i16 {
    var prog = try h.assembleImage(gpa, src);
    defer prog.deinit();
    const bytes = try image.write(gpa, &prog);
    defer gpa.free(bytes);
    var img = try image.parse(gpa, bytes);
    defer img.deinit(gpa);
    var r = try play.play(gpa, &img, pkts, .{ .configure_arm = true, .y_writes = y_writes });
    errdefer r.deinit(gpa);
    if (r.trap) |t| {
        std.debug.print("trap {t} at q 0x{X}, packet {?d}\n", .{ t.err, t.pc, t.packet });
        return error.Trapped;
    }
    try testing.expectEqual(pkts.len, r.packets);
    return r.pcm;
}

fn le32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// The access units of a tools/aacdec dump (dsp/test/aac.zig), without the state before them.
fn aacUnits(gpa: std.mem.Allocator, dump: []const u8) ![][]const u8 {
    const nch = le32(dump, 8);
    const count = le32(dump, 16);
    const units = try gpa.alloc([]const u8, count);
    var p: usize = 20 + nch * (4 + 4096) + 4;
    for (units) |*u| {
        const len = le32(dump, p);
        u.* = dump[p + 4 .. p + 4 + len];
        p += 4 + len + 4 * 1024 * nch;
    }
    return units;
}

test "the AAC image plays configure-armed as the twin decodes from packet 0" {
    const gpa = testing.allocator;
    const fi = 4;
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    try aac.imageSource(gpa, &src.writer, "lib", fi, 2);
    inline for (.{ "pink.ff_pns", "clicks.aac_at" }) |name| {
        const dump = @embedFile(name ++ ".pkts");
        try testing.expectEqual(@as(u32, fi), le32(dump, 4));
        try testing.expectEqual(@as(u32, 2), le32(dump, 8));
        const units = try aacUnits(gpa, dump);
        defer gpa.free(units);
        // AAC-LC, freq_index 4, 2 channels (ISO/IEC 14496-3 1.6.2.1 AudioSpecificConfig)
        var dec = try ref.dsp.aac.decoder.Decoder.init(&.{ 0x12, 0x10 });
        const want = try gpa.alloc(i16, units.len * 2048);
        defer gpa.free(want);
        for (units, 0..) |u, k| try dec.decode(u, want[k * 2048 ..][0..2048]);
        const got = try playImage(gpa, src.written(), units, &.{});
        defer gpa.free(got);
        try testing.expectEqualSlices(i16, want, got);
    }
}

test "the MP3 image plays configure-armed as the twin decodes from frame 0" {
    const gpa = testing.allocator;
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    try mp3.imageSource(gpa, &src.writer, "lib");
    inline for (.{ "clicks.m2.mp3", "heavy.cbr.mp3" }) |file| {
        const fr = try mp3.frames(gpa, @embedFile(file));
        defer gpa.free(fr);
        const n = @min(fr.len, 24);
        var dec: ref.dsp.mp3.decoder.Decoder = .{};
        var want: std.ArrayList(i16) = .empty;
        defer want.deinit(gpa);
        var buf: [2304]i16 = undefined;
        for (fr[0..n]) |frame| {
            const f = try dec.decode(frame, &buf);
            try want.appendSlice(gpa, buf[0 .. @as(usize, f.header.samples()) * f.header.channels()]);
        }
        const got = try playImage(gpa, src.written(), fr[0..n], &.{});
        defer gpa.free(got);
        try testing.expectEqualSlices(i16, want.items, got);
    }
}

test "the ALAC image plays configure-armed as the twin decodes from packet 0" {
    const gpa = testing.allocator;
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    try alac.imageSource(gpa, &src.writer, "lib");
    inline for (.{ "tone.at", "clicks.o30.ff" }) |name| {
        // tools/alacdec's dump (dsp/test/alac.zig): the config, then each packet and its PCM
        const dump = @embedFile(name ++ ".pkts");
        const nch = le32(dump, 24);
        const count = le32(dump, 28);
        const pkts = try gpa.alloc([]const u8, count);
        defer gpa.free(pkts);
        var want: std.ArrayList(i16) = .empty;
        defer want.deinit(gpa);
        var at: usize = 32;
        for (pkts) |*pkt| {
            const len = le32(dump, at);
            pkt.* = dump[at + 4 .. at + 4 + len];
            at += 4 + len;
            const n = le32(dump, at);
            at += 4;
            for (0..n * nch) |i| try want.append(gpa, @truncate(@as(i32, @bitCast(le32(dump, at + 4 * i)))));
            at += 4 * n * nch;
        }
        // the per-track configure words the host writes (specs/alac.md)
        const cfg = [_]host.Param{
            .{ .addr = 0xFD80, .value = 0x1F },
            .{ .addr = 0xFD82, .value = le32(dump, 8) },
            .{ .addr = 0xFD83, .value = le32(dump, 12) },
            .{ .addr = 0xFD84, .value = le32(dump, 20) },
            .{ .addr = 0xFD85, .value = le32(dump, 16) },
        };
        const got = try playImage(gpa, src.written(), pkts, &cfg);
        defer gpa.free(got);
        try testing.expectEqualSlices(i16, want.items, got);
    }
}
