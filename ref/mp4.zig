//! The ALAC, AAC or Opus track of an MP4 (ISO/IEC 14496-12 boxes): its configuration and its
//! packets, in order, from stsz, stsc and stco or co64. For AAC the configuration is the
//! AudioSpecificConfig from the esds box's DecoderSpecificInfo (ISO/IEC 14496-1 7.2.6, 14496-14);
//! for Opus the dOps box ("Encapsulation of Opus in ISO Base Media File Format", Xiph), whose
//! trimming comes from the edit list (elst) and the sample durations (stts).
const std = @import("std");

pub const Error = error{ NoAlacTrack, BadBox, Unsupported };

fn be32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}

/// The payload of the first box named `name` among the boxes in `b`.
fn child(b: []const u8, name: []const u8) ?[]const u8 {
    var p: usize = 0;
    while (p + 8 <= b.len) {
        var size: usize = be32(b, p);
        var hdr: usize = 8;
        if (size == 1) {
            size = @intCast(std.mem.readInt(u64, b[p + 8 ..][0..8], .big));
            hdr = 16;
        } else if (size == 0) size = b.len - p;
        if (size < hdr or p + size > b.len) return null;
        if (std.mem.eql(u8, b[p + 4 .. p + 8], name)) return b[p + hdr .. p + size];
        p += size;
    }
    return null;
}

pub const Codec = enum { alac, aac, opus };

pub const Track = struct {
    codec: Codec = .alac,
    /// ALAC's magic cookie, AAC's AudioSpecificConfig, or Opus's dOps payload.
    cookie: []const u8,
    /// mdhd's timescale, and mvhd's (edit durations are in the latter).
    timescale: u32 = 0,
    movie_timescale: u32 = 0,
    /// The elst payload, if any, and the stts entries.
    elst: ?[]const u8 = null,
    stts: []const u8 = &.{},
    sizes: []const u8, // stsz entries
    uniform: u32,
    count: u32,
    stsc: []const u8,
    chunks: []const u8,
    co64: bool,
};

/// An expandable descriptor's tag and payload at `b[p..]` (ISO/IEC 14496-1 8.3.3).
fn descriptor(b: []const u8, p: usize) ?struct { tag: u8, body: []const u8, end: usize } {
    if (p >= b.len) return null;
    var q = p + 1;
    var len: usize = 0;
    for (0..4) |_| {
        if (q >= b.len) return null;
        len = len << 7 | (b[q] & 0x7F);
        q += 1;
        if (b[q - 1] & 0x80 == 0) break;
    }
    if (q + len > b.len) return null;
    return .{ .tag = b[p], .body = b[q .. q + len], .end = q + len };
}

/// The DecoderSpecificInfo inside an esds payload: ES_Descriptor (3), DecoderConfigDescriptor
/// (4, 13 fixed bytes), DecoderSpecificInfo (5) (ISO/IEC 14496-1 7.2.6.5, 7.2.6.6).
fn esdsConfig(esds: []const u8) ?[]const u8 {
    if (esds.len < 4) return null;
    const es = descriptor(esds, 4) orelse return null;
    if (es.tag != 3 or es.body.len < 3) return null;
    const flags = es.body[2];
    var p: usize = 3;
    if (flags & 0x80 != 0) p += 2; // dependsOn_ES_ID
    if (flags & 0x40 != 0) {
        if (p >= es.body.len) return null;
        p += 1 + es.body[p]; // URL
    }
    if (flags & 0x20 != 0) p += 2; // OCR_ES_Id
    while (descriptor(es.body, p)) |d| : (p = d.end) {
        if (d.tag != 4 or d.body.len < 13) continue;
        var q: usize = 13;
        while (descriptor(d.body, q)) |e| : (q = e.end) if (e.tag == 5) return e.body;
    }
    return null;
}

/// The box `name` inside an audio sample entry: the entry's 8-byte header, 8 bytes of
/// SampleEntry, the audio fields (20 bytes; QuickTime sound versions 1 and 2 add 16 and 36),
/// then its boxes.
fn entryBox(entry: []const u8, name: []const u8) ?[]const u8 {
    if (entry.len < 36) return null;
    const version = std.mem.readInt(u16, entry[16..18], .big);
    const at: usize = switch (version) {
        0 => 36,
        1 => 52,
        2 => 72,
        else => return null,
    };
    if (entry.len < at) return null;
    return child(entry[at..], name);
}

/// mvhd's or mdhd's timescale: after version/flags, the creation and modification times (32 or
/// 64 bits each, by version).
fn timescale(b: []const u8) ?u32 {
    if (b.len < 4) return null;
    const at: usize = if (b[0] == 1) 20 else 12;
    if (b.len < at + 4) return null;
    return be32(b, at);
}

/// The Opus sample entry's dOps box (OpusSpecificBox), big-endian.
pub const Dops = struct {
    channels: u8,
    /// 48 kHz samples to drop at the start when there is no edit list.
    pre_skip: u16,
    input_rate: u32,
    /// Q8 dB.
    gain: i16,

    /// ChannelMappingFamily 0 (mono or stereo, one stream) only.
    pub fn parse(b: []const u8) Error!Dops {
        if (b.len < 11) return error.BadBox;
        if (b[0] != 0 or b[10] != 0 or b[1] == 0 or b[1] > 2) return error.Unsupported;
        return .{
            .channels = b[1],
            .pre_skip = std.mem.readInt(u16, b[2..4], .big),
            .input_rate = be32(b, 4),
            .gain = std.mem.readInt(i16, b[8..10], .big),
        };
    }
};

/// The span of decoded samples to keep, in media timescale units.
pub const Span = struct {
    start: u64,
    /// null: to the end.
    length: ?u64,
};

/// The first non-empty edit: media_time, and segment_duration scaled from the movie timescale
/// to the media one (0: to the end). With no edit list, from `default_start` to the end of the
/// sample durations.
pub fn span(t: *const Track, default_start: u64) Error!Span {
    if (t.elst) |e| {
        if (e.len < 8) return error.BadBox;
        const v1 = e[0] == 1;
        const n: usize = be32(e, 4);
        const size: usize = if (v1) 20 else 12;
        if (e.len < 8 + n * size) return error.BadBox;
        for (0..n) |i| {
            const r = e[8 + i * size ..];
            const dur: u64 = if (v1) std.mem.readInt(u64, r[0..8], .big) else be32(r, 0);
            const mt: i64 = if (v1) std.mem.readInt(i64, r[8..16], .big) else @as(i32, @bitCast(be32(r, 4)));
            if (mt < 0) continue; // an empty edit: a delay before the media
            if (dur == 0 or t.movie_timescale == 0) return .{ .start = @intCast(mt), .length = null };
            return .{ .start = @intCast(mt), .length = dur * t.timescale / t.movie_timescale };
        }
    }
    var total: u64 = 0;
    for (0..t.stts.len / 8) |i| total += @as(u64, be32(t.stts, i * 8)) * be32(t.stts, i * 8 + 4);
    return .{ .start = default_start, .length = total -| default_start };
}

pub fn findTrack(file: []const u8) Error!Track {
    const moov = child(file, "moov") orelse return error.NoAlacTrack;
    var p: usize = 0;
    while (p + 8 <= moov.len) {
        const size = be32(moov, p);
        if (size < 8 or p + size > moov.len) return error.BadBox;
        defer p += size;
        if (!std.mem.eql(u8, moov[p + 4 .. p + 8], "trak")) continue;
        const trak = moov[p + 8 .. p + size];
        const mdia = child(trak, "mdia") orelse continue;
        const minf = child(mdia, "minf") orelse continue;
        const stbl = child(minf, "stbl") orelse continue;
        const stsd = child(stbl, "stsd") orelse continue;
        // version/flags, count, then the sample entry: size, 'alac', 28 bytes of audio fields,
        // then its 'alac' config box
        if (stsd.len < 44) continue;
        const entry = stsd[8..@min(stsd.len, 8 + be32(stsd, 8))];
        const kind = stsd[12..16];
        const codec: Codec = if (std.mem.eql(u8, kind, "alac")) .alac else if (std.mem.eql(u8, kind, "mp4a")) .aac else if (std.mem.eql(u8, kind, "Opus")) .opus else continue;
        const cookie = switch (codec) {
            .alac => stsd[44..],
            .aac => esdsConfig(entryBox(entry, "esds") orelse continue) orelse continue,
            .opus => entryBox(entry, "dOps") orelse continue,
        };
        const mdhd = child(mdia, "mdhd") orelse return error.BadBox;
        const mvhd = child(moov, "mvhd") orelse return error.BadBox;
        const stts = child(stbl, "stts") orelse return error.BadBox;
        if (stts.len < 8 or stts.len < 8 + 8 * @as(usize, be32(stts, 4))) return error.BadBox;
        const stsz = child(stbl, "stsz") orelse return error.BadBox;
        const stsc = child(stbl, "stsc") orelse return error.BadBox;
        const co64 = child(stbl, "co64");
        const stco = co64 orelse child(stbl, "stco") orelse return error.BadBox;
        return .{
            .codec = codec,
            .cookie = cookie,
            .timescale = timescale(mdhd) orelse return error.BadBox,
            .movie_timescale = timescale(mvhd) orelse return error.BadBox,
            .elst = if (child(trak, "edts")) |e| child(e, "elst") else null,
            .stts = stts[8 .. 8 + 8 * @as(usize, be32(stts, 4))],
            .uniform = be32(stsz, 4),
            .count = be32(stsz, 8),
            .sizes = stsz[12..],
            .stsc = stsc[8 .. 8 + 12 * be32(stsc, 4)],
            .chunks = stco[8..],
            .co64 = co64 != null,
        };
    }
    return error.NoAlacTrack;
}

/// The track's packets in order: stsc runs give the samples per chunk from first_chunk on.
pub const Packets = struct {
    file: []u8,
    t: Track,
    chunk: usize = 0,
    in_chunk: u32 = 0,
    run: usize = 0,
    off: usize = 0,
    sample: u32 = 0,

    pub fn init(file: []u8) Error!Packets {
        return .{ .file = file, .t = try findTrack(file) };
    }

    fn chunkCount(self: *const Packets) usize {
        return if (self.t.co64) self.t.chunks.len / 8 else self.t.chunks.len / 4;
    }

    fn chunkOffset(self: *const Packets, c: usize) usize {
        if (self.t.co64) return @intCast(std.mem.readInt(u64, self.t.chunks[c * 8 ..][0..8], .big));
        return be32(self.t.chunks, c * 4);
    }

    /// The next packet, or null after the last. Its bytes are the file's, writable.
    pub fn next(self: *Packets) Error!?[]u8 {
        const t = &self.t;
        while (true) {
            if (self.sample >= t.count or self.chunk >= self.chunkCount()) return null;
            while (self.run + 1 < t.stsc.len / 12 and self.chunk + 1 >= be32(t.stsc, (self.run + 1) * 12)) self.run += 1;
            const per = be32(t.stsc, self.run * 12 + 4);
            if (self.in_chunk == 0) self.off = self.chunkOffset(self.chunk);
            if (self.in_chunk >= per) {
                self.chunk += 1;
                self.in_chunk = 0;
                continue;
            }
            const len: usize = if (t.uniform != 0) t.uniform else be32(t.sizes, self.sample * 4);
            if (self.off + len > self.file.len) return error.BadBox;
            const pkt = self.file[self.off .. self.off + len];
            self.off += len;
            self.in_chunk += 1;
            self.sample += 1;
            return pkt;
        }
    }
};

test "dOps and the edit list give the Opus trim" {
    // ffmpeg's dOps for mono: version 0, 1 channel, pre-skip 312, 48 kHz, gain 0, family 0
    const dops = try Dops.parse(&.{ 0, 1, 0x01, 0x38, 0, 0, 0xbb, 0x80, 0, 0, 0 });
    try std.testing.expectEqual(@as(u16, 312), dops.pre_skip);
    try std.testing.expectEqual(@as(u8, 1), dops.channels);
    try std.testing.expectError(error.Unsupported, Dops.parse(&.{ 0, 6, 0x01, 0x38, 0, 0, 0xbb, 0x80, 0, 0, 1, 4, 2, 0, 1, 2, 3, 4, 5 }));
    // one edit: 96000 valid samples from media time 312; 101 packets of 960
    const elst = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 1, 0, 0x01, 0x77, 0x00, 0, 0, 0x01, 0x38, 0, 1, 0, 0 };
    const stts = [_]u8{ 0, 0, 0, 101, 0, 0, 0x03, 0xc0 };
    var t: Track = .{ .cookie = &.{}, .sizes = &.{}, .uniform = 0, .count = 101, .stsc = &.{}, .chunks = &.{}, .co64 = false, .timescale = 48000, .movie_timescale = 48000, .elst = &elst, .stts = &stts };
    try std.testing.expectEqual(Span{ .start = 312, .length = 96000 }, try span(&t, 312));
    t.elst = null;
    try std.testing.expectEqual(Span{ .start = 312, .length = 96960 - 312 }, try span(&t, 312));
}
