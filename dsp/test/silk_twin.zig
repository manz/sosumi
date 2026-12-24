//! The oracle's mono SILK call (ref/opus/silk/decoder.zig `Decoder.decode` with one internal
//! and one output channel; RFC 6716 4.2) restated stage by stage, with a snapshot after each,
//! for the sm1 stage tests (dsp/lib/opus_silk*.sm). `calls` gives every SILK call of a packet
//! file (SILK-only and hybrid mono packets of one frame), each with the oracle's SILK state
//! just before it; the test below checks the restatement against the oracle's own `decode`.
const std = @import("std");
const opus = @import("opus");
const pk = @import("opus_pkts.zig");
const report = @import("stats.zig").report;

pub const range = opus.range;
pub const fx = opus.fx;
pub const t = opus.silk.tables;
pub const p = opus.silk.params;
pub const core = opus.silk.core;
pub const wide = opus.silk.wide;
pub const Silk = opus.silk.decoder.Decoder;
pub const Resampler = opus.resampler.Resampler;
pub const Control = opus.silk.decoder.Control;

/// One SILK call's stages; `rd_*` is the range decoder after the stage.
pub const Snap = struct {
    /// the packet header (first call of a packet only): VAD and LBRR flags, LBRR skipped
    vad: [3]bool = @splat(false),
    lbrr: [3]bool = @splat(false),
    lbrr_frames: usize = 0,
    rd_hdr: range.Decoder = undefined,
    /// the parameter state before the indices (delta coding state after the LBRR frames)
    ps_idx: p.State = undefined,
    cond: p.CondCoding = .independently,
    ix: p.Indices = .{},
    rd_idx: range.Decoder = undefined,
    pulses: [p.max_frame_length]i16 = @splat(0),
    rd_pulses: range.Decoder = undefined,
    /// decode_parameters: the state before and after, the control, the NLSFs
    ps_par: p.State = undefined,
    ix_par: p.Indices = .{},
    ctl: p.Control = .{},
    ps_after: p.State = undefined,
    /// the synthesis: the core state before and after, its output
    core_before: core.State = .{},
    xq: [p.max_frame_length]i16 = @splat(0),
    core_after: core.State = .{},
    /// the resampler's input (the last sample before, then the frame less its last), its
    /// state before and after, the output at 48 kHz
    rs_in: [p.max_frame_length]i16 = @splat(0),
    rs_before: Resampler = undefined,
    out: [960]i16 = @splat(0),
    n_out: usize = 0,
    rs_after: Resampler = undefined,
};

const Chan = @TypeOf(@as(Silk, undefined).ch[0]);

/// silk_decoder_set_fs (decoder.zig Channel.setFs), restated.
fn setFs(c: *Chan, fs_khz: u8) void {
    c.subfr_length = 5 * @as(usize, fs_khz);
    const frame_length = c.ps.nb_subfr * c.subfr_length;
    if (c.fs_khz != fs_khz) c.resampler = Resampler.init(@as(u32, fs_khz) * 1000);
    if (c.fs_khz != fs_khz or frame_length != c.frame_length) {
        const four = c.ps.nb_subfr == 4;
        c.ps.pitch_contour_icdf = if (fs_khz == 8)
            (if (four) &t.pitch_contour_nb_icdf else &t.pitch_contour_10ms_nb_icdf)
        else
            (if (four) &t.pitch_contour_icdf else &t.pitch_contour_10ms_icdf);
        if (c.fs_khz != fs_khz) {
            c.ltp_mem_length = 20 * @as(usize, fs_khz);
            if (fs_khz == 16) {
                c.ps.lpc_order = 16;
                c.ps.cb = &t.nlsf_cb_wb;
                c.ps.pitch_lag_low_bits_icdf = &t.uniform8_icdf;
            } else {
                c.ps.lpc_order = 10;
                c.ps.cb = &t.nlsf_cb_nb_mb;
                c.ps.pitch_lag_low_bits_icdf = if (fs_khz == 12) &t.uniform6_icdf else &t.uniform4_icdf;
            }
            c.ps.first_frame_after_reset = true;
            c.lag_prev = 100;
            c.ps.last_gain_index = 10;
            c.prev_signal_type = .inactive;
            c.core.out_buf = @splat(0);
            c.core.slpc_q14 = @splat(0);
        }
        c.fs_khz = fs_khz;
        c.ps.fs_khz = fs_khz;
        c.frame_length = frame_length;
    }
}

/// The oracle's `decode` for one mono call (one internal channel, mono out), its stages
/// snapshotted into `s`. `self` is updated as `decode` would; `out` gets n_out samples.
pub fn call(self: *Silk, ctl: Control, dec: *range.Decoder, out: []i16, s: *Snap) !usize {
    std.debug.assert(self.channels == 1 and ctl.internal_channels == 1);
    const c = &self.ch[0];
    if (ctl.first_frame) c.n_frames_decoded = 0;
    if (c.n_frames_decoded == 0) {
        switch (ctl.payload_ms) {
            10 => {
                c.n_frames_per_packet = 1;
                c.ps.nb_subfr = 2;
            },
            20 => {
                c.n_frames_per_packet = 1;
                c.ps.nb_subfr = 4;
            },
            40 => {
                c.n_frames_per_packet = 2;
                c.ps.nb_subfr = 4;
            },
            60 => {
                c.n_frames_per_packet = 3;
                c.ps.nb_subfr = 4;
            },
            else => return error.InvalidFrame,
        }
        setFs(c, @intCast((ctl.internal_rate >> 10) + 1));
    }
    self.channels_api = 1;
    self.channels_internal = 1;
    if (c.n_frames_decoded == 0) {
        for (0..c.n_frames_per_packet) |i| c.vad_flags[i] = dec.bitLogp(1);
        c.lbrr_flags = @splat(false);
        if (dec.bitLogp(1)) {
            if (c.n_frames_per_packet == 1) {
                c.lbrr_flags[0] = true;
            } else {
                const tab: []const u8 = if (c.n_frames_per_packet == 2) &t.lbrr_flags_2_icdf else &t.lbrr_flags_3_icdf;
                const sym = dec.icdf(tab, 8) + 1;
                for (0..c.n_frames_per_packet) |i| c.lbrr_flags[i] = (sym >> @intCast(i)) & 1 != 0;
            }
        }
        for (0..c.n_frames_per_packet) |i| {
            if (!c.lbrr_flags[i]) continue;
            const cond: p.CondCoding = if (i > 0 and c.lbrr_flags[i - 1]) .conditionally else .independently;
            var ix: p.Indices = .{};
            var pulses: [p.max_frame_length]i16 = undefined;
            p.decodeIndices(&c.ps, &ix, dec, true, cond);
            p.decodePulses(dec, &pulses, ix.signal_type, ix.quant_offset_type, c.frame_length);
            s.lbrr_frames += 1;
        }
    }
    s.vad = c.vad_flags;
    s.lbrr = c.lbrr_flags;
    s.rd_hdr = dec.*;

    const l = c.frame_length;
    const cond: p.CondCoding = if (c.n_frames_decoded == 0) .independently else .conditionally;
    // decodeFrame
    s.cond = cond;
    s.ps_idx = c.ps;
    p.decodeIndices(&c.ps, &c.ix, dec, c.vad_flags[c.n_frames_decoded], cond);
    s.ix = c.ix;
    s.rd_idx = dec.*;
    var pulses: [p.max_frame_length]i16 = @splat(0);
    p.decodePulses(dec, &pulses, c.ix.signal_type, c.ix.quant_offset_type, l);
    s.pulses = pulses;
    s.rd_pulses = dec.*;
    var pc: p.Control = .{};
    s.ps_par = c.ps;
    s.ix_par = c.ix;
    p.decodeParameters(&c.ps, &c.ix, &pc, cond);
    s.ctl = pc;
    s.ps_after = c.ps;
    s.core_before = c.core;
    var buf: [p.max_frame_length + 2]i16 = undefined;
    core.decode(&c.core, &c.ps, &c.ix, &pc, &pulses, buf[2..][0..l], c.subfr_length, c.ltp_mem_length);
    const mv = c.ltp_mem_length - l;
    std.mem.copyForwards(i16, c.core.out_buf[0..mv], c.core.out_buf[l..][0..mv]);
    @memcpy(c.core.out_buf[mv..][0..l], buf[2..][0..l]);
    c.prev_signal_type = c.ix.signal_type;
    c.ps.first_frame_after_reset = false;
    c.lag_prev = pc.pitch_l[c.ps.nb_subfr - 1];
    @memcpy(s.xq[0..l], buf[2..][0..l]);
    s.core_after = c.core;
    c.n_frames_decoded += 1;
    // mono: two samples of history, the resampler on buf[1 .. 1 + l]
    buf[0..2].* = self.stereo.s_mid;
    self.stereo.s_mid = buf[l..][0..2].*;
    const n_out = c.ps.nb_subfr * 240;
    @memcpy(s.rs_in[0..l], buf[1 .. 1 + l]);
    s.rs_before = c.resampler;
    _ = c.resampler.run(s.out[0..n_out], buf[1 .. 1 + l]);
    s.rs_after = c.resampler;
    s.n_out = n_out;
    @memcpy(out[0..n_out], s.out[0..n_out]);
    self.prev_decode_only_middle = false;
    return n_out;
}

/// One SILK call of a packet file: the packet, the frame's byte offset in it and the range
/// decoder before the call, the control, the oracle's SILK state before (reset already
/// applied as the Opus layer applies it).
pub const Call = struct {
    pkt: []const u8,
    rd: range.Decoder,
    ctl: Control,
    before: Silk,
};

/// The SILK calls of the mono one-frame (code 0) SILK-only and hybrid packets of `pkts`, in
/// order, from a run of the whole oracle decoder (caller frees).
pub fn calls(gpa: std.mem.Allocator, pkts: []const []const u8) ![]Call {
    var list: std.ArrayList(Call) = .empty;
    errdefer list.deinit(gpa);
    const dec = try gpa.create(opus.decoder.Decoder);
    defer gpa.destroy(dec);
    dec.* = opus.decoder.Decoder.init(1);
    const s = try gpa.create(Snap);
    defer gpa.destroy(s);
    var pcm: [opus.decoder.max_frame * 2]i16 = undefined;
    for (pkts) |pt| {
        const toc = opus.packet.Toc.parse(pt[0]);
        if (toc.mode != .celt and pt[0] & 3 == 0 and !toc.stereo and pt.len > 2) {
            var si = dec.silk;
            if (dec.prev_mode == .celt) si.reset();
            const rate: u32 = if (toc.mode == .silk) switch (toc.bandwidth) {
                .nb => 8000,
                .mb => 12000,
                else => 16000,
            } else 16000;
            var rd = range.Decoder.init(pt[1..]);
            var decoded: usize = 0;
            var out: [960]i16 = undefined;
            while (decoded < toc.frame_size) {
                const ctl: Control = .{
                    .internal_channels = 1,
                    .internal_rate = rate,
                    .payload_ms = @max(10, toc.frame_size / 48),
                    .first_frame = decoded == 0,
                };
                try list.append(gpa, .{ .pkt = pt, .rd = rd, .ctl = ctl, .before = si });
                s.* = .{};
                decoded += try call(&si, ctl, &rd, &out, s);
            }
        }
        _ = try dec.decode(pt, &pcm);
    }
    return list.toOwnedSlice(gpa);
}

fn check(gpa: std.mem.Allocator, bytes: []const u8) !usize {
    const pkts = try pk.split(gpa, bytes);
    defer gpa.free(pkts);
    const cs = try calls(gpa, pkts);
    defer gpa.free(cs);
    const s = try gpa.create(Snap);
    defer gpa.destroy(s);
    const a = try gpa.create(Silk);
    defer gpa.destroy(a);
    const b = try gpa.create(Silk);
    defer gpa.destroy(b);
    for (cs) |c| {
        a.* = c.before;
        b.* = c.before;
        var da = c.rd;
        var db = c.rd;
        s.* = .{};
        var oa: [960]i16 = undefined;
        var ob: [960]i16 = undefined;
        const na = try call(a, c.ctl, &da, &oa, s);
        const nb = try b.decode(c.ctl, &db, &ob);
        try std.testing.expectEqual(nb, na);
        try std.testing.expectEqualSlices(i16, ob[0..nb], oa[0..na]);
        try std.testing.expectEqual(db.rng, da.rng);
        try std.testing.expect(std.mem.eql(u8, std.mem.asBytes(&a.ch[0].core), std.mem.asBytes(&b.ch[0].core)));
        try std.testing.expectEqualSlices(i16, &b.ch[0].resampler.delay_buf, &a.ch[0].resampler.delay_buf);
    }
    return cs.len;
}

test "the twin restates the oracle's SILK call" {
    const gpa = std.testing.allocator;
    inline for (.{ "modes.pkts", "silk_nb.pkts", "silk_mb.pkts", "silk_wb.pkts", "silk_wb10.pkts", "silk_wb60.pkts" }) |f| {
        const n = try check(gpa, @embedFile(f));
        report("silk twin {s}: {d} calls\n", .{ f, n });
    }
}
