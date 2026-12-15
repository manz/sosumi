//! The Opus decoder (RFC 6716 §4), after libopus src/opus_decoder.c opus_decode_frame and
//! opus_decode_native: packet to frames, SILK, CELT or both per frame, the redundant CELT
//! frames of mode switches (§4.5.1), the cross-fades, and the output gain. Output is 48 kHz.
//!
//! No packet loss concealment: a lost packet is silence of its duration, and a mode switch
//! without a redundant frame cross-fades from silence where libopus fades from its PLC.
const std = @import("std");
const fx = @import("fx.zig");
const range = @import("range.zig");
const packet = @import("packet.zig");
const celt = @import("celt/decoder.zig");
const mdct = @import("celt/mdct.zig");
const silk = @import("silk/decoder.zig");

const Mode = packet.Mode;
const Word = fx.Word;
const Acc = fx.Acc;

pub const Error = packet.Error || error{ BufferTooSmall, InvalidFrame };

const f20 = 960;
const f10 = 480;
const f5 = 240;
const f2_5 = 120;
/// The largest packet: 120 ms.
pub const max_frame = 5760;

pub const Decoder = struct {
    channels: u2,
    celt: celt.Decoder,
    silk: silk.Decoder,
    stream_channels: u2,
    bandwidth: packet.Bandwidth = .fb,
    mode: Mode = .celt,
    prev_mode: ?Mode = null,
    /// Samples per frame of the last packet.
    frame_size: usize = f2_5,
    prev_redundancy: bool = false,
    /// libopus's rangeFinal: the range state after the last frame, xored with the redundant
    /// frame's.
    range_final: u32 = 0,
    /// Output gain in Q8 dB (the MP4 dOps box's OutputGain).
    decode_gain: i16 = 0,

    pub fn init(channels: u2) Decoder {
        return .{
            .channels = channels,
            .celt = celt.Decoder.init(channels),
            .silk = silk.Decoder.init(channels),
            .stream_channels = channels,
        };
    }

    /// Cross-fade over 2.5 ms with the squared CELT window: out = w in2 + (1 - w) in1.
    fn smoothFade(self: *const Decoder, in1: []const i16, in2: []const i16, out: []i16) void {
        const cc: usize = self.channels;
        for (0..cc) |c| for (0..f2_5) |i| {
            const w: Word = fx.w(fx.mul(mdct.window[i], mdct.window[i]) >> 31);
            const k = i * cc + c;
            const acc = fx.mul(w, in2[k]) + fx.mul(32767 - w, in1[k]);
            out[k] = @intCast(acc >> 15);
        };
    }

    fn endBand(bw: packet.Bandwidth) usize {
        return switch (bw) {
            .nb => 13,
            .mb, .wb => 17,
            .swb => 19,
            .fb => 21,
        };
    }

    /// One frame (opus_decode_frame, no FEC). `data` empty: lost.
    fn decodeFrame(self: *Decoder, data_in: []const u8, pcm: []i16, frame_size_in: usize) Error!usize {
        const cc: usize = self.channels;
        var data = data_in;
        var len = data.len;
        var frame_size: usize = @min(frame_size_in, max_frame / 2);
        if (len <= 1) {
            data = &.{};
            len = 0;
            frame_size = @min(frame_size, self.frame_size);
        }
        if (data.len == 0) {
            // no concealment: silence, and the next frame starts as after a reset of the mode
            @memset(pcm[0 .. frame_size * cc], 0);
            return frame_size;
        }
        const audiosize = self.frame_size;
        const mode = self.mode;
        const bandwidth = self.bandwidth;
        var dec = range.Decoder.init(data);
        if (audiosize > frame_size) return error.BufferTooSmall;
        frame_size = audiosize;
        const celt_accum = mode != .celt and frame_size >= f10;
        var transition = false;
        if (self.prev_mode) |pm| {
            if ((mode == .celt and pm != .celt and !self.prev_redundancy) or (mode != .celt and pm == .celt)) transition = true;
        }
        // the transition's 5 ms come from libopus's PLC; here they are silence
        var pcm_transition: [f5 * 2]i16 = @splat(0);
        var pcm_silk: [f10 * 2]i16 = undefined;
        if (mode != .celt) {
            const out = if (celt_accum) pcm else pcm_silk[0 .. @max(f10, frame_size) * cc];
            if (self.prev_mode == .celt) self.silk.reset();
            const internal_rate: u32 = if (mode == .silk) switch (bandwidth) {
                .nb => 8000,
                .mb => 12000,
                else => 16000,
            } else 16000;
            var decoded: usize = 0;
            while (decoded < frame_size) {
                const got = self.silk.decode(.{
                    .internal_channels = self.stream_channels,
                    .internal_rate = internal_rate,
                    .payload_ms = @max(10, audiosize / 48),
                    .first_frame = decoded == 0,
                }, &dec, out[decoded * cc ..]) catch return error.InvalidFrame;
                decoded += got;
            }
        }
        var start_band: usize = 0;
        var redundancy = false;
        var redundancy_bytes: usize = 0;
        var celt_to_silk = false;
        if (mode != .celt and dec.tell() + 17 + 20 * @as(i32, @intFromBool(mode == .hybrid)) <= 8 * @as(i32, @intCast(len))) {
            redundancy = if (mode == .hybrid) dec.bitLogp(12) else true;
            if (redundancy) {
                celt_to_silk = dec.bitLogp(1);
                redundancy_bytes = if (mode == .hybrid) dec.uint(256) + 2 else len - @as(usize, @intCast((dec.tell() + 7) >> 3));
                if (redundancy_bytes > len or (len - redundancy_bytes) * 8 < dec.tell()) {
                    len = 0;
                    redundancy_bytes = 0;
                    redundancy = false;
                } else len -= redundancy_bytes;
                dec.storage -= @intCast(redundancy_bytes);
            }
        }
        if (mode != .celt) start_band = 17;
        if (redundancy) transition = false;
        self.celt.end = endBand(bandwidth);
        self.celt.stream_channels = self.stream_channels;
        var redundant_audio: [f5 * 2]i16 = undefined;
        var redundant_rng: u32 = 0;
        if (redundancy and celt_to_silk) {
            self.celt.start = 0;
            var rdec = range.Decoder.init(data[len .. len + redundancy_bytes]);
            self.celt.decode(&rdec, redundancy_bytes, f5, &redundant_audio, false);
            redundant_rng = self.celt.rng;
        }
        self.celt.start = start_band;
        if (mode != .silk) {
            const celt_frame = @min(f20, frame_size);
            if (self.prev_mode) |pm| if (mode != pm and !self.prev_redundancy) self.celt.reset();
            self.celt.decode(&dec, len, celt_frame, pcm, celt_accum);
        } else {
            if (!celt_accum) @memset(pcm[0 .. frame_size * cc], 0);
            if (self.prev_mode == .hybrid and !(redundancy and celt_to_silk and self.prev_redundancy)) {
                // a hybrid -> SILK switch: let the MDCT fade out on a silence frame
                self.celt.start = 0;
                const silent = [2]u8{ 0xFF, 0xFF };
                var sdec = range.Decoder.init(&silent);
                self.celt.decode(&sdec, 2, f2_5, pcm, celt_accum);
            }
        }
        if (mode != .celt and !celt_accum) {
            for (pcm[0 .. frame_size * cc], pcm_silk[0 .. frame_size * cc]) |*o, s| o.* = fx.sat16(@as(i32, o.*) + s);
        }
        if (redundancy and !celt_to_silk) {
            self.celt.reset();
            self.celt.start = 0;
            var rdec = range.Decoder.init(data[len .. len + redundancy_bytes]);
            self.celt.decode(&rdec, redundancy_bytes, f5, &redundant_audio, false);
            redundant_rng = self.celt.rng;
            const at = cc * (frame_size - f2_5);
            self.smoothFade(pcm[at..], redundant_audio[cc * f2_5 ..], pcm[at..]);
        }
        if (redundancy and celt_to_silk and (self.prev_mode != .silk or self.prev_redundancy)) {
            @memcpy(pcm[0 .. f2_5 * cc], redundant_audio[0 .. f2_5 * cc]);
            self.smoothFade(redundant_audio[cc * f2_5 ..], pcm[cc * f2_5 ..], pcm[cc * f2_5 ..]);
        }
        if (transition) {
            if (audiosize >= f5) {
                @memcpy(pcm[0 .. f2_5 * cc], pcm_transition[0 .. f2_5 * cc]);
                self.smoothFade(pcm_transition[cc * f2_5 ..], pcm[cc * f2_5 ..], pcm[cc * f2_5 ..]);
            } else {
                self.smoothFade(&pcm_transition, pcm, pcm);
            }
        }
        self.range_final = if (len <= 1) 0 else dec.rng ^ redundant_rng;
        self.prev_mode = mode;
        self.prev_redundancy = redundancy and !celt_to_silk;
        return audiosize;
    }

    /// Decodes one packet into `pcm` (interleaved, `channels` wide, up to 5760 samples per
    /// channel). Returns the samples per channel.
    pub fn decode(self: *Decoder, data: []const u8, pcm: []i16) Error!usize {
        const p = try packet.parse(data);
        if (p.count * p.toc.frame_size * self.channels > pcm.len) return error.BufferTooSmall;
        self.mode = p.toc.mode;
        self.bandwidth = p.toc.bandwidth;
        self.frame_size = p.toc.frame_size;
        self.stream_channels = if (p.toc.stereo) 2 else 1;
        var n: usize = 0;
        for (p.frames[0..p.count]) |f| {
            n += try self.decodeFrame(f, pcm[n * self.channels ..], pcm.len / self.channels - n);
        }
        self.applyGain(pcm[0 .. n * self.channels]);
        return n;
    }

    /// The output gain: pcm * 2^(gain / (20 log10 2 * 256)) (Opus in ISOBMFF, dOps), as libopus's
    /// celt_exp2 of a Q8 dB value.
    fn applyGain(self: *const Decoder, pcm: []i16) void {
        if (self.decode_gain == 0) return;
        const m = @import("mathops.zig");
        // 6.48814081e-4 in Q25: log2(10) / (20 * 256)
        const g = m.exp2(fx.w(fx.mulRnd(21771, self.decode_gain, 15)));
        // g is Q16, up to 2^16 * 2^14: split it so each product stays 24 x 24
        for (pcm) |*s| {
            const hi = fx.mul(s.*, fx.w(g >> 8)) >> 8;
            const lo = fx.mul(s.*, fx.w(g & 0xff)) >> 16;
            s.* = fx.sat16(hi + lo);
        }
    }

    /// A lost or unreadable packet: `n` samples of silence per channel.
    pub fn silence(self: *Decoder, n: usize, pcm: []i16) void {
        @memset(pcm[0 .. n * self.channels], 0);
    }
};

/// Decodes opus_demo-framed packets, checking each final range and the samples per channel.
fn decodeDemo(bit: []const u8, channels: u2, expect_n: usize) !void {
    var dec = Decoder.init(channels);
    var pcm: [max_frame * 2]i16 = undefined;
    var pos: usize = 0;
    var total: usize = 0;
    var energy: u64 = 0;
    while (pos + 8 <= bit.len) {
        const len = std.mem.readInt(u32, bit[pos..][0..4], .big);
        const rng = std.mem.readInt(u32, bit[pos + 4 ..][0..4], .big);
        const data = bit[pos + 8 ..][0..len];
        pos += 8 + len;
        const n = try dec.decode(data, &pcm);
        try std.testing.expectEqual(rng, dec.range_final);
        for (pcm[0 .. n * channels]) |s| energy += @as(u64, @abs(s));
        total += n;
    }
    try std.testing.expectEqual(expect_n, total);
    try std.testing.expect(energy > 0);
}

// The first six packets of three RFC 8251 test vectors: 02 (SILK NB, 60 ms), 05 (hybrid SWB,
// 20 ms) and 11 (CELT FB stereo, 20 ms, multi-frame packets).
test "short packets decode with the encoder's final range" {
    try decodeDemo(@embedFile("testdata/silk.bit"), 2, 6 * 2880);
    try decodeDemo(@embedFile("testdata/hybrid.bit"), 1, 6 * 960);
    try decodeDemo(@embedFile("testdata/celt.bit"), 2, 17280);
}
