//! The TOC byte and the four frame packings of RFC 6716 §3 (libopus src/opus.c,
//! opus_packet_parse_impl, undelimited form).
const std = @import("std");

pub const Error = error{InvalidPacket};

pub const Mode = enum { silk, hybrid, celt };

pub const Bandwidth = enum(u3) { nb, mb, wb, swb, fb };

pub const Toc = struct {
    mode: Mode,
    bandwidth: Bandwidth,
    /// Samples per frame at 48 kHz: 120, 240, 480, 960, 1920 or 2880.
    frame_size: u16,
    stereo: bool,

    /// RFC 6716 §3.1, Table 2.
    pub fn parse(b: u8) Toc {
        const config = b >> 3;
        const stereo = b & 0x4 != 0;
        if (config < 12) {
            const sizes = [4]u16{ 480, 960, 1920, 2880 };
            return .{ .mode = .silk, .bandwidth = @fromBackingInt(@intCast(config >> 2)), .frame_size = sizes[config & 3], .stereo = stereo };
        }
        if (config < 16) {
            return .{
                .mode = .hybrid,
                .bandwidth = if (config < 14) .swb else .fb,
                .frame_size = if (config & 1 == 0) 480 else 960,
                .stereo = stereo,
            };
        }
        const bws = [4]Bandwidth{ .nb, .wb, .swb, .fb };
        return .{
            .mode = .celt,
            .bandwidth = bws[(config - 16) >> 2],
            .frame_size = @as(u16, 120) << @intCast(config & 3),
            .stereo = stereo,
        };
    }
};

pub const max_frames = 48;

pub const Packet = struct {
    toc: Toc,
    count: usize,
    frames: [max_frames][]const u8,
};

/// A frame length: one byte below 252, else two (§3.2.1).
fn parseSize(data: []const u8) Error!struct { len: usize, bytes: usize } {
    if (data.len < 1) return error.InvalidPacket;
    if (data[0] < 252) return .{ .len = data[0], .bytes = 1 };
    if (data.len < 2) return error.InvalidPacket;
    return .{ .len = 4 * @as(usize, data[1]) + data[0], .bytes = 2 };
}

/// Splits a packet into its frames (§3.2). Padding is skipped.
pub fn parse(data: []const u8) Error!Packet {
    if (data.len == 0) return error.InvalidPacket;
    var p: Packet = .{ .toc = Toc.parse(data[0]), .count = 0, .frames = undefined };
    var sizes: [max_frames]usize = undefined;
    var pos: usize = 1;
    var len: usize = data.len - 1;
    var last: usize = len;
    switch (data[0] & 3) {
        0 => p.count = 1,
        1 => {
            p.count = 2;
            if (len & 1 != 0) return error.InvalidPacket;
            last = len / 2;
            sizes[0] = last;
        },
        2 => {
            p.count = 2;
            const s = try parseSize(data[pos..]);
            len -= s.bytes;
            if (s.len > len) return error.InvalidPacket;
            pos += s.bytes;
            sizes[0] = s.len;
            last = len - s.len;
        },
        else => {
            if (len < 1) return error.InvalidPacket;
            const ch = data[pos];
            pos += 1;
            len -= 1;
            p.count = ch & 0x3F;
            if (p.count == 0 or @as(usize, p.toc.frame_size) * p.count > 5760) return error.InvalidPacket;
            if (ch & 0x40 != 0) {
                while (true) {
                    if (len == 0) return error.InvalidPacket;
                    const b = data[pos];
                    pos += 1;
                    len -= 1;
                    const tmp: usize = if (b == 255) 254 else b;
                    if (tmp > len) return error.InvalidPacket;
                    len -= tmp;
                    if (b != 255) break;
                }
            }
            if (ch & 0x80 != 0) {
                last = len;
                for (0..p.count - 1) |i| {
                    const s = try parseSize(data[pos .. pos + len]);
                    len -= s.bytes;
                    if (s.len > len) return error.InvalidPacket;
                    pos += s.bytes;
                    sizes[i] = s.len;
                    if (s.bytes + s.len > last) return error.InvalidPacket;
                    last -= s.bytes + s.len;
                }
            } else {
                // one division per CBR packet, as restoring steps
                last = @import("range.zig").udiv(@intCast(len), @intCast(p.count));
                if (last * p.count != len) return error.InvalidPacket;
                for (0..p.count - 1) |i| sizes[i] = last;
            }
        },
    }
    if (last > 1275) return error.InvalidPacket;
    sizes[p.count - 1] = last;
    for (0..p.count) |i| {
        p.frames[i] = data[pos .. pos + sizes[i]];
        pos += sizes[i];
    }
    return p;
}

const testing = std.testing;

test "TOC configurations map to mode, bandwidth and frame size" {
    const silk = Toc.parse(9 << 3); // config 9: SILK WB 20 ms
    try testing.expectEqual(Mode.silk, silk.mode);
    try testing.expectEqual(Bandwidth.wb, silk.bandwidth);
    try testing.expectEqual(@as(u16, 960), silk.frame_size);
    const hyb = Toc.parse(15 << 3 | 4); // config 15: hybrid FB 20 ms, stereo
    try testing.expectEqual(Mode.hybrid, hyb.mode);
    try testing.expectEqual(Bandwidth.fb, hyb.bandwidth);
    try testing.expect(hyb.stereo);
    const celt = Toc.parse(28 << 3); // config 28: CELT FB 2.5 ms
    try testing.expectEqual(Mode.celt, celt.mode);
    try testing.expectEqual(@as(u16, 120), celt.frame_size);
    try testing.expectEqual(@as(u16, 2880), Toc.parse(3 << 3).frame_size);
}

test "code 1 splits evenly, code 2 reads the first length" {
    const p1 = try parse(&.{ 1, 0xA, 0xB, 0xC, 0xD });
    try testing.expectEqual(@as(usize, 2), p1.count);
    try testing.expectEqualSlices(u8, &.{ 0xC, 0xD }, p1.frames[1]);
    try testing.expectError(error.InvalidPacket, parse(&.{ 1, 0xA, 0xB, 0xC }));
    const p2 = try parse(&.{ 2, 1, 0xA, 0xB, 0xC });
    try testing.expectEqualSlices(u8, &.{0xA}, p2.frames[0]);
    try testing.expectEqualSlices(u8, &.{ 0xB, 0xC }, p2.frames[1]);
}

test "code 3 with padding and VBR lengths" {
    // 3 frames, VBR, padded by 2: lengths 1, 2, the rest (1)
    const p = try parse(&.{ 3, 0xC3, 2, 1, 2, 0xA, 0xB, 0xB, 0xC, 0, 0 });
    try testing.expectEqual(@as(usize, 3), p.count);
    try testing.expectEqualSlices(u8, &.{0xA}, p.frames[0]);
    try testing.expectEqualSlices(u8, &.{ 0xB, 0xB }, p.frames[1]);
    try testing.expectEqualSlices(u8, &.{0xC}, p.frames[2]);
    // 2.5 ms x 49 frames exceeds 120 ms
    try testing.expectError(error.InvalidPacket, parse(&.{ 16 << 3 | 3, 49 }));
}

test "two-byte frame lengths" {
    var buf: [1 + 2 + 300 + 1]u8 = @splat(0);
    buf[0] = 2;
    buf[1] = 252 + 0; // 252 + 4 * 12 = 300
    buf[2] = 12;
    buf[303] = 7;
    const p = try parse(&buf);
    try testing.expectEqual(@as(usize, 300), p.frames[0].len);
    try testing.expectEqualSlices(u8, &.{7}, p.frames[1]);
}
