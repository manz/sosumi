//! Decodes Opus with the reference model to interleaved s16le at 48 kHz.
//!
//!     opusdec in.m4a out.s16 [--count] [--dump=out.pkts [--from=N] [--count=N]]
//!     opusdec --demo in.bit out.s16 [--mono]
//!
//! An .m4a holds Opus in MP4 (Xiph's Opus in ISOBMFF, ref/mp4.zig): the dOps box gives the
//! channel count and output gain; the edit list the samples kept (pre-skip and end trim), or
//! without one, PreSkip and the sample durations. --demo reads opus_demo's framing (per packet
//! a 4-byte big-endian length, the 4-byte encoder final range, the payload), as the RFC 8251
//! test vectors are stored, decodes to stereo (--mono: mono) and checks every packet's final
//! range. --count prints the per-frame operation counts of ref/opus/count.zig by mode and
//! frame size. --dump writes packets from..from + count (all by default) for the sm1 program,
//! in `x17 play -p`'s framing (per packet a little-endian u32 length, then the bytes): each
//! packet's bytes are its length as two big-endian bytes, then the packet (specs/opus.md, "sm1
//! program"), since the host passes no length the program can read (questions.md Q37).
const std = @import("std");
const opus = @import("opus");
const mp4 = @import("ref").mp4;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var demo = false;
    var mono = false;
    var counts = false;
    var dump: Dump = .{};
    var paths: [2][]const u8 = undefined;
    var np: usize = 0;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--demo")) {
            demo = true;
        } else if (std.mem.eql(u8, a, "--mono")) {
            mono = true;
        } else if (std.mem.eql(u8, a, "--count")) {
            counts = true;
        } else if (std.mem.startsWith(u8, a, "--dump=")) {
            dump.path = a["--dump=".len..];
        } else if (std.mem.startsWith(u8, a, "--from=")) {
            dump.from = try std.fmt.parseInt(usize, a["--from=".len..], 10);
        } else if (std.mem.startsWith(u8, a, "--count=")) {
            dump.count = try std.fmt.parseInt(usize, a["--count=".len..], 10);
        } else if (np < 2) {
            paths[np] = a;
            np += 1;
        }
    }
    if (np != 2) {
        std.debug.print("usage: opusdec in.m4a out.s16 [--count] [--dump=out.pkts [--from=N] [--count=N]] | opusdec --demo in.bit out.s16 [--mono]\n", .{});
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.readFileAlloc(io, paths[0], gpa, .limited(1 << 31));
    defer gpa.free(file);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    defer dump.out.deinit(gpa);
    const ok = if (demo) try decodeDemo(gpa, file, &out, if (mono) 1 else 2) else try decodeMp4(gpa, file, &out, counts, &dump);
    try cwd.writeFile(io, .{ .sub_path = paths[1], .data = out.items });
    if (dump.path) |p| try cwd.writeFile(io, .{ .sub_path = p, .data = dump.out.items });
    if (!ok) std.process.exit(1);
}

fn appendPcm(gpa: std.mem.Allocator, out: *std.ArrayList(u8), pcm: []const i16) !void {
    for (pcm) |s| {
        var b: [2]u8 = undefined;
        std.mem.writeInt(i16, &b, s, .little);
        try out.appendSlice(gpa, &b);
    }
}

/// opus_demo framing. Returns whether every final range matched.
fn decodeDemo(gpa: std.mem.Allocator, file: []const u8, out: *std.ArrayList(u8), channels: u2) !bool {
    var dec = opus.decoder.Decoder.init(channels);
    var pcm: [opus.decoder.max_frame * 2]i16 = undefined;
    var pos: usize = 0;
    var packets: usize = 0;
    var mismatches: usize = 0;
    var failed: usize = 0;
    var last_n: usize = 960;
    while (pos + 8 <= file.len) {
        const len = std.mem.readInt(u32, file[pos..][0..4], .big);
        const rng = std.mem.readInt(u32, file[pos + 4 ..][0..4], .big);
        pos += 8;
        if (pos + len > file.len) break;
        const data = file[pos .. pos + len];
        pos += len;
        packets += 1;
        const n = dec.decode(data, &pcm) catch |e| blk: {
            if (failed < 5) std.debug.print("packet {d}: {s}\n", .{ packets - 1, @errorName(e) });
            failed += 1;
            dec.silence(last_n, &pcm);
            break :blk last_n;
        };
        last_n = n;
        if (dec.range_final != rng) {
            if (mismatches < 5) std.debug.print("packet {d}: final range {x:0>8}, expected {x:0>8}\n", .{ packets - 1, dec.range_final, rng });
            mismatches += 1;
        }
        try appendPcm(gpa, out, pcm[0 .. n * channels]);
    }
    std.debug.print("{d} packets, {d} failed, {d} final range mismatches\n", .{ packets, failed, mismatches });
    return failed == 0 and mismatches == 0;
}

/// Per TOC config (mode, bandwidth, frame size) and channel layout: packets, frames, and the
/// operation totals and per-frame maxima.
const Tally = struct {
    packets: u64 = 0,
    frames: u64 = 0,
    sum: opus.count.Counts = .{},
    max: opus.count.Counts = .{},
};

fn tally(t: *Tally, frames: u64) void {
    const c = opus.count.c;
    t.packets += 1;
    t.frames += frames;
    inline for (@typeInfo(opus.count.Counts).@"struct".field_names) |name| {
        @field(t.sum, name) += @field(c, name);
        @field(t.max, name) = @max(@field(t.max, name), @field(c, name) / frames);
    }
}

fn printTallies(tallies: *const [64]Tally) void {
    const names = [_][]const u8{ "silk", "hybrid", "celt" };
    const bws = [_][]const u8{ "nb", "mb", "wb", "swb", "fb" };
    std.debug.print("{s:<6} {s:<3} {s:>5} {s:>2} {s:>7} | per frame: mean (max) of mul, lut, div, div_steps, sym\n", .{ "mode", "bw", "ms", "ch", "frames" });
    for (tallies, 0..) |*t, i| {
        if (t.frames == 0) continue;
        const toc = opus.packet.Toc.parse(@intCast((i >> 1) << 3 | (i & 1) << 2));
        std.debug.print("{s:<6} {s:<3} {d:>5.1} {d:>2} {d:>7} |", .{ names[@intFromEnum(toc.mode)], bws[@intFromEnum(toc.bandwidth)], @as(f64, @floatFromInt(toc.frame_size)) / 48.0, (i & 1) + 1, t.frames });
        inline for (@typeInfo(opus.count.Counts).@"struct".field_names) |name| {
            std.debug.print(" {d} ({d})", .{ @field(t.sum, name) / t.frames, @field(t.max, name) });
        }
        std.debug.print("\n", .{});
    }
}

/// --dump's packets.
const Dump = struct {
    path: ?[]const u8 = null,
    from: usize = 0,
    count: usize = std.math.maxInt(usize),
    out: std.ArrayList(u8) = .empty,

    fn add(self: *Dump, gpa: std.mem.Allocator, i: usize, data: []const u8) !void {
        if (self.path == null or i < self.from or i - self.from >= self.count) return;
        var n: [4]u8 = undefined;
        std.mem.writeInt(u32, &n, @intCast(data.len + 2), .little);
        try self.out.appendSlice(gpa, &n);
        try self.out.appendSlice(gpa, &.{ @intCast(data.len >> 8 & 0xFF), @intCast(data.len & 0xFF) });
        try self.out.appendSlice(gpa, data);
    }
};

/// Opus in MP4. Returns whether every packet decoded.
fn decodeMp4(gpa: std.mem.Allocator, file: []u8, out: *std.ArrayList(u8), counts: bool, dump: *Dump) !bool {
    var packets = try mp4.Packets.init(file);
    const t = &packets.t;
    if (t.codec != .opus) return error.NotOpus;
    const dops = try mp4.Dops.parse(t.cookie);
    const ts: u64 = t.timescale;
    if (ts == 0) return error.BadBox;
    const sp = try mp4.span(t, @as(u64, dops.pre_skip) * ts / 48000);
    // to 48 kHz samples
    const start = sp.start * 48000 / ts;
    const end: ?u64 = if (sp.length) |l| start + l * 48000 / ts else null;
    const channels: u2 = @intCast(dops.channels);
    var dec = opus.decoder.Decoder.init(channels);
    dec.decode_gain = dops.gain;
    var pcm: [opus.decoder.max_frame * 2]i16 = undefined;
    var pos: u64 = 0; // 48 kHz samples decoded so far
    var n_packets: usize = 0;
    var failed: usize = 0;
    var last_n: usize = 960;
    var tallies: [64]Tally = @splat(.{});
    while (try packets.next()) |data| {
        try dump.add(gpa, n_packets, data);
        n_packets += 1;
        opus.count.reset();
        const n = dec.decode(data, &pcm) catch |e| blk: {
            if (failed < 5) std.debug.print("packet {d}: {s}\n", .{ n_packets - 1, @errorName(e) });
            failed += 1;
            dec.silence(last_n, &pcm);
            break :blk last_n;
        };
        if (counts and n != 0 and data.len > 0) {
            const toc = data[0];
            tally(&tallies[(toc >> 3) << 1 | @intFromBool(toc & 4 != 0)], n / opus.packet.Toc.parse(toc).frame_size);
        }
        last_n = n;
        // keep [start, end)
        const lo = @min(@max(start, pos), pos + n) - pos;
        const hi = if (end) |e| @min(@max(e, pos), pos + n) - pos else n;
        if (hi > lo) try appendPcm(gpa, out, pcm[lo * channels .. hi * channels]);
        pos += n;
    }
    std.debug.print("{d} packets, {d} failed; {d} channel(s), kept samples {d}..{?d} of {d}\n", .{ n_packets, failed, channels, start, end, pos });
    if (counts) printTallies(&tallies);
    return failed == 0;
}
