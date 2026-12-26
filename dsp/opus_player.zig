//! The Opus program's x17 image (specs/opus.md, "sm1 program"): one init pass carrying the
//! ring's header and the tables as .xdata and .ydata, then the decoder pass.
const std = @import("std");
const h = @import("harness.zig");
const map = @import("map.zig");
const aac = @import("aac_player.zig");
const opus = @import("opus");
const memmap = @import("asm").memmap;
const host = @import("host");

pub const Error = error{ Starved, Status } || host.Error || std.mem.Allocator.Error;

/// Opus packets through x17's host model under the mono map: before each arm the host stores
/// the packet's length at Y:0xFD86 (specs/opus.md, "Host contract"), then runs opus_packet to
/// its stop and drains the ring's one slot (mono: a unit a sample, 960 a 20 ms frame).
pub const Player = struct {
    host: host.Host,
    prog: []const u32,
    bundles: usize = 0,

    pub fn init(gpa: std.mem.Allocator, prog: []const u32) Error!Player {
        return initFor(gpa, prog, .podcast);
    }

    /// `init` with a variant's staging.
    pub fn initFor(gpa: std.mem.Allocator, prog: []const u32, v: Variant) Error!Player {
        var p: Player = .{
            .host = try host.Host.init(gpa, .{ .rate_hz = 48000, .max_bundles = 1 << 30 }),
            .prog = prog,
        };
        errdefer p.host.deinit();
        p.host.state.map = tableFor(v);
        try stageFor(&p.host.state, gpa, v);
        try h.putY(&p.host.state, gpa, map.at("OPUS_ON"), 0);
        return p;
    }

    /// Counts the bundles run at each syllable into `counts` (dspplay --profile).
    pub fn profile(self: *Player, counts: []u64) void {
        self.host.state.profile = counts;
    }

    pub fn deinit(self: *Player) void {
        self.host.deinit();
    }

    /// One packet: the PCM the host took (mono), valid until the next call.
    pub fn feed(self: *Player, gpa: std.mem.Allocator, packet: []const u8) Error![]const i16 {
        self.host.pcm.clearRetainingCapacity();
        try self.host.state.hostPutY(gpa, host_len, @intCast(packet.len));
        const r = try self.host.feed(self.prog, packet);
        self.bundles = r.bundles;
        if (r.waiting) return error.Starved;
        return self.host.pcm.items;
    }
};

/// The decoder pass assembled from dsp/lib (caller frees).
pub fn assembleProgram(gpa: std.mem.Allocator) ![]u32 {
    return programSites(gpa, null);
}

/// `assembleProgram`, also listing where each bundle came from when `sites` is set.
pub fn programSites(gpa: std.mem.Allocator, sites: ?*std.ArrayList(h.Site)) ![]u32 {
    return variantSites(gpa, .podcast, sites);
}

/// A variant's decoder pass, listing where each bundle came from when `sites` is set.
pub fn variantSites(gpa: std.mem.Allocator, v: Variant, sites: ?*std.ArrayList(h.Site)) ![]u32 {
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    try program(&src.writer, "lib", v);
    return h.assembleSites(gpa, src.written(), sites);
}
const syn = @import("opus_syn.zig");

/// The mono podcast map (specs/opus.md, "Memory map"; facts 1185, 1186, 1188, 1197): X
/// 0..0x247F in 4-byte cells, Y 0..0x2FFF in 2-byte cells (SRAM 0x18000..0x1DFFF), X 0x2000..
/// above it at 0x1E000.
pub const map_lines = [_][]const u8{
    "x address=0000-1fff base=0x10000",
    "x address=2000-247f base=0x1e000",
    "y address=0000-2fff",
};

/// The stereo music map: the mono map, then channel 1's X (lib/opus_map.sm X2S..) over SRAM only
/// the podcast image's SILK uses, as X or as Y, and fact 1197's spare below 0x1FF00 (the last
/// line's block runs past it; nothing there is touched). Nothing on P's lanes: with X there (Q56)
/// channel 1 came back wrong now and then at divider 0 (chikuma rig, 2026-12-22).
pub const music_lines = [_][]const u8{
    "x address=0000-1fff base=0x10000",
    "x address=2000-247f base=0x1e000",
    "x address=2800-297f base=0x14000",
    "x address=2980-2a7f base=0x19400",
    "x address=2a80-2aff base=0x1b500",
    "x address=2b00-2e7f base=0x1f200",
    "x address=2e80-36ff base=0x1b700",
    "y address=0000-2fff",
};

/// The descriptor table of `map_lines`, as x17 compiles them.
pub fn monoTable() memmap.Table {
    return tableFor(.podcast);
}

/// The descriptor table of a variant's map lines.
pub fn tableFor(v: Variant) memmap.Table {
    const lines = v.mapLines();
    var regs: [8]memmap.Region = undefined;
    for (lines, 0..) |l, i| regs[i] = switch (memmap.parseLine(l)) {
        .ok => |r| r,
        .err => unreachable,
    };
    var m: memmap.Map = undefined;
    if (memmap.compile(regs[0..lines.len], 0, &m)) |_| unreachable;
    return m.table;
}

/// The host's store before each arm: the packet's length in bytes (specs/opus.md).
pub const host_len = 0xFD86;

/// The images built from the one Opus source: the podcast image decodes every mode (mono); the
/// music image is CELT only (specs/opus.md, "Music image"), its hooks in lib/opus_music.sm.
pub const Variant = enum {
    podcast,
    music,

    /// The variant's hooks into opus_main, included after the libraries.
    fn hooks(v: Variant) []const u8 {
        return switch (v) {
            .podcast => "opus_podcast",
            .music => "opus_music",
        };
    }

    /// Its main code after the pins, ending at the halt.
    fn main(v: Variant) []const u8 {
        return switch (v) {
            .podcast => "opus_main",
            .music => "opus_mmain",
        };
    }

    /// Its `.map` lines: the music image adds channel 1's X (lib/opus_map.sm, X2S..).
    pub fn mapLines(v: Variant) []const []const u8 {
        return switch (v) {
            .podcast => &map_lines,
            .music => &music_lines,
        };
    }

    /// The leaves it places after the entry: the music image leaves SILK's out.
    fn leaves(v: Variant) []const []const u8 {
        return switch (v) {
            .podcast => &.{ "opus_rds", "opus_cls", "opus_bls", "opus_silks", "opus_ops" },
            .music => &.{ "opus_rds", "opus_cls", "opus_bls", "opus_ops" },
        };
    }
};

/// The libraries the decoder pass includes, in order.
pub const libs = [_][]const u8{ "bitcore", "stream", "mem", "ring", "opus_map", "opus_rd", "opus_celt", "opus_side", "opus_alloc", "opus_fine", "opus_pvq", "opus_vq", "opus_bands", "opus_syn", "opus_mdct", "opus_silk", "opus_op", "opus" };

/// ec_tell_frac's thresholds (RFC 6716 4.1.6, libopus entcode.c).
pub const tell_corr = [8]i32{ 35733, 38967, 42495, 46340, 50535, 55109, 60097, 65535 };

/// Everything the program reads before writing: the ring's header, one slot of 960 stereo
/// frames, and the tables.
pub fn stage(st: *h.emu.State, gpa: std.mem.Allocator) !void {
    return stageFor(st, gpa, .podcast);
}

/// `stage` for a variant: the music image stages none of SILK's tables or state.
pub fn stageFor(st: *h.emu.State, gpa: std.mem.Allocator, variant: Variant) !void {
    try h.stageRing(st, gpa, 1, map.at("OUT_LEN"));
    for (tell_corr, 0..) |v, k| try h.putY(st, gpa, map.at("YT_CORR") + @as(u32, @intCast(k)), v - 32768);
    // CELT: the energies' state as libopus's decoder starts it (celt_decoder.c, opus_custom_
    // decoder_init): oldEBands 0, oldLogE and oldLogE2 -28 in Q10
    for (0..42) |i| {
        const k: u32 = @intCast(i);
        try h.putX(st, gpa, map.at("EB_OLD") + k, 0);
        try h.putX(st, gpa, map.at("EB_LOGE") + k, -28 << 10);
        try h.putX(st, gpa, map.at("EB_LOGE2") + k, -28 << 10);
    }
    const ct = opus.celt.tables;
    try putBytes(st, gpa, map.at("YT_SMALL"), &ct.small_energy_icdf);
    for (ct.pred_coef, 0..) |c, k| try h.putY(st, gpa, map.at("YT_COEF") + @as(u32, @intCast(k)), @divExact(c, 256));
    for (ct.beta_coef, 0..) |c, k| try h.putY(st, gpa, map.at("YT_BETA") + @as(u32, @intCast(k)), c);
    for (0..4) |lm| for (0..2) |intra| {
        try putBytes(st, gpa, map.at("YT_EPROB") + @as(u32, @intCast(84 * lm + 42 * intra)), &ct.e_prob_model[lm][intra]);
    };
    std.debug.assert(map.at("YT_CORR") + 8 == map.at("YT_END"));
    for (0..4) |lm| for (ct.tf_select_table[lm], 0..) |v, k| {
        try h.putY(st, gpa, map.at("YT_TFSEL") + @as(u32, @intCast(8 * lm + k)), v);
    };
    try putBytes(st, gpa, map.at("YT_SPREAD"), &ct.spread_icdf);
    try putBytes(st, gpa, map.at("YT_TRIM"), &ct.trim_icdf);
    for (ct.ebands, 0..) |v, k| try h.putY(st, gpa, map.at("YT_EB") + @as(u32, @intCast(k)), v);
    // M eBands by LM, then N = 120 M, for ebm (opus_bands.sm)
    for (0..4) |lm| {
        const row = map.at("YT_EBM") + @as(u32, @intCast(32 * lm));
        for (ct.ebands, 0..) |v, k| try h.putY(st, gpa, row + @as(u32, @intCast(k)), @as(i32, v) << @intCast(lm));
        try h.putY(st, gpa, row + 22, @as(i32, 120) << @intCast(lm));
    }
    std.debug.assert(map.at("YT_EBM") + 4 * 32 <= map.at("YS_CG"));
    std.debug.assert(map.at("YS_ST") + map.at("NST") * map.at("STW") <= map.at("YT_EBM"));
    try putBytes(st, gpa, map.at("YT_CAPS"), &ct.cache_caps);
    try putBytes(st, gpa, map.at("YT_ALLOC"), &ct.band_allocation);
    for (ct.log_n, 0..) |v, k| try h.putY(st, gpa, map.at("YT_LOGN") + @as(u32, @intCast(k)), v);
    std.debug.assert(map.at("YT_LOGN") + ct.log_n.len == map.at("YT2_END"));
    // PVQ U(n, k), rows 3..14 as hi/lo15 pairs, and each row's X address less 2 (pu_sub)
    for (ct.pvq_u_data[ct.pvq_u_row[3]..], 0..) |v, k| {
        const x = map.at("PVQU") + 2 * @as(u32, @intCast(k));
        try h.putX(st, gpa, x, @intCast(v >> 15));
        try h.putX(st, gpa, x + 1, @intCast(v & 0x7FFF));
    }
    std.debug.assert(2 * (ct.pvq_u_data.len - ct.pvq_u_row[3]) == map.at("PVQU_LEN"));
    for (3..15) |a| try h.putY(st, gpa, map.at("YT_PVQR") + @as(u32, @intCast(a)), @intCast(map.at("PVQU") + 2 * (@as(u32, ct.pvq_u_row[a]) - ct.pvq_u_row[3])));
    // the walk down the rows at one column (opus_pvq.sm); rows under 3 are not read, only stepped
    // over by delay slots, so they stand on row 3
    try h.putY(st, gpa, map.at("YT_PVQR") + 2, @intCast(map.at("PVQU")));
    for (2..15) |a| {
        const step: i32 = if (a > 3) 2 * (@as(i32, @intCast(ct.pvq_u_row[a - 1])) - @as(i32, @intCast(ct.pvq_u_row[a]))) else 0;
        try h.putY(st, gpa, map.at("YT_PVQD") + 14 - @as(u32, @intCast(a)), step - 1);
    }
    // quant_all_bands (libopus bands.c, rate.h): the pulse cache, compute_qn's exp2_table8,
    // ordery_table, the bit (de)interleave tables, celt_sqrt(n << 22) for lowband_out
    for (ct.cache_index, 0..) |v, k| try h.putY(st, gpa, map.at("YT_CIDX") + @as(u32, @intCast(k)), v);
    try putBytes(st, gpa, map.at("YT_CBITS"), &ct.cache_bits);
    for (exp2_table8, 0..) |v, k| try h.putY(st, gpa, map.at("YT_EXP8") + @as(u32, @intCast(k)), v);
    try putBytes(st, gpa, map.at("YT_ORD"), &ordery_table);
    try putBytes(st, gpa, map.at("YT_BIL"), &bit_interleave);
    try putBytes(st, gpa, map.at("YT_BDL"), &bit_deinterleave);
    for (0..177) |n| try h.putY(st, gpa, map.at("YT_SQN") + @as(u32, @intCast(n)), @intCast(opus.mathops.sqrt(@as(opus.fx.Acc, @intCast(n)) << 22)));
    for (ct.e_means[0..21], 0..) |v, k| try h.putY(st, gpa, map.at("YT_EMEANS") + @as(u32, @intCast(k)), v);
    for (2..257) |d| {
        const r: i32 = @intCast((1 << 23) / d + 1);
        try h.putY(st, gpa, map.at("YT_RCP") + @as(u32, @intCast(2 * d)), r >> 12);
        try h.putY(st, gpa, map.at("YT_RCP") + @as(u32, @intCast(2 * d + 1)), r & 0xFFF);
    }
    std.debug.assert(map.at("YT_EMEANS") + 21 == map.at("YT4_END"));
    // the synthesis: the IMDCT's tables and descriptors (opus_syn.zig)
    try syn.stage(st, gpa);
    switch (variant) {
        .podcast => try @import("silk_stage.zig").stage(st, gpa),
        .music => try syn.stageMusic(st, gpa),
    }
    // one coded channel until a frame says otherwise (opus_map.sm CL_C ..)
    inline for (.{ .{ "CL_C", 1 }, .{ "CL_CH", 0 }, .{ "CL_C1", 0 }, .{ "CL_AF", 8 }, .{ "CL_INT", 0 }, .{ "CL_DUAL", 0 } }) |e| try h.putY(st, gpa, map.at(e[0]), e[1]);
    // the Opus layer (opus_op.sm): no frame before; the TOC's configs (RFC 6716 3.1)
    try h.putY(st, gpa, map.at("OP_PM"), 3);
    try h.putY(st, gpa, map.at("OP_PRED"), 0);
    for (0..32) |c| try h.putY(st, gpa, map.at("YT_CFG") + @as(u32, @intCast(c)), tocConfig(c));
    try h.putY(st, gpa, map.at("OP_FF"), -1); // the silent frame's bytes 0xFF, 0xFF
    try zeroUnset(st, gpa, &unset_x, &unset_y);
    if (variant == .music) try zeroUnset(st, gpa, &unset_music_x, &unset_music_y);
}

/// The words the decoder reads before it writes them, as 0, so that what the device leaves in
/// SRAM across images never reaches the output (the stream's state is staged above): the first
/// frame's slot, and scratch and table gaps that paired loads read on the side (x17's read
/// log over every Opus clip with none staged, runs closer than 16 words merged).
/// `opus.zig`'s unset-read and poison tests check the list.
const unset_x = [_][2]u32{ .{ 0x08F0, 0x08F0 }, .{ 0x0968, 0x0969 }, .{ 0x09B8, 0x0AF8 }, .{ 0x0BA0, 0x0BA0 }, .{ 0x0BF0, 0x0BF0 }, .{ 0x0CB0, 0x0CB0 }, .{ 0x0D28, 0x0D28 }, .{ 0x0D88, 0x1017 }, .{ 0x1082, 0x115E }, .{ 0x20D8, 0x20D9 } };
const unset_y = [_][2]u32{ .{ 0x0021, 0x0021 }, .{ 0x0080, 0x043F }, .{ 0x0BBC, 0x0BC1 }, .{ 0x10CD, 0x1191 }, .{ 0x11D0, 0x1281 }, .{ 0x1937, 0x1937 }, .{ 0x1968, 0x1968 }, .{ 0x233A, 0x2346 } };

/// The music image's own: a stereo frame's paired loads also read around each channel's shapes
/// and coefficients (XS, X2S) before it writes them, past channel 1's folding copy (X2NORM), and
/// in one gap of the bit tables.
const unset_music_x = [_][2]u32{ .{ map.at("XS"), map.at("XS") + 959 }, .{ map.at("X2S"), map.at("DM2") - 1 } };
const unset_music_y = [_][2]u32{.{ 0x15A6, 0x15A7 }};

fn zeroUnset(st: *h.emu.State, gpa: std.mem.Allocator, xs: []const [2]u32, ys: []const [2]u32) !void {
    for (xs) |r| for (r[0]..r[1] + 1) |a| {
        if (!st.x_mem.contains(@intCast(a))) try st.x_mem.put(gpa, @intCast(a), 0);
    };
    for (ys) |r| for (r[0]..r[1] + 1) |a| {
        if (!st.y_mem.contains(@intCast(a))) try st.y_mem.put(gpa, @intCast(a), 0);
    };
}

/// YT_CFG's word for a TOC config (RFC 6716 3.1): fs / 120 | mode << 5 | CELT's end band << 7
/// | SILK's internal rate / 4 << 12. Bandwidth: SILK by config / 4 (NB, MB, WB), hybrid SWB,
/// FB, CELT NB, WB, SWB, FB; end bands 13, 17, 17, 19, 21 (NB .. FB); rate 8, 12, 16 kHz.
fn tocConfig(c: usize) i32 {
    const ends = [5]i32{ 13, 17, 17, 19, 21 };
    var fs: i32 = undefined;
    var mode: i32 = undefined;
    var bw: usize = undefined;
    if (c < 12) {
        mode = 0;
        bw = c / 4;
        fs = ([4]i32{ 480, 960, 1920, 2880 })[c % 4];
    } else if (c < 16) {
        mode = 1;
        bw = 3 + (c / 2) % 2;
        fs = @as(i32, 480) << @intCast(c % 2);
    } else {
        mode = 2;
        const b = (c - 16) / 4;
        bw = b + @min(b, 1);
        fs = @as(i32, 120) << @intCast(c % 4);
    }
    const rate: i32 = 8 + 4 * @as(i32, @intCast(@min(bw, 2)));
    return @divExact(fs, 120) | mode << 5 | ends[bw] << 7 | @divExact(rate, 4) << 12;
}

const exp2_table8 = [8]i32{ 16384, 17866, 19483, 21247, 23170, 25267, 27554, 30048 };
const ordery_table = [30]u8{ 1, 0, 3, 0, 2, 1, 7, 0, 4, 3, 6, 1, 5, 2, 15, 0, 8, 7, 12, 3, 11, 4, 14, 1, 9, 6, 13, 2, 10, 5 };
const bit_interleave = [16]u8{ 0, 1, 1, 1, 2, 3, 3, 3, 2, 3, 3, 3, 2, 3, 3, 3 };
const bit_deinterleave = [16]u8{ 0x00, 0x03, 0x0C, 0x0F, 0x30, 0x33, 0x3C, 0x3F, 0xC0, 0xC3, 0xCC, 0xCF, 0xF0, 0xF3, 0xFC, 0xFF };

fn putBytes(st: *h.emu.State, gpa: std.mem.Allocator, at: u32, bytes: []const u8) !void {
    for (bytes, 0..) |b, k| try h.putY(st, gpa, at + @as(u32, @intCast(k)), b);
}

/// The decoder pass's first P row (`.pass decoder, ROW`, x17 ASSEMBLY.md): 6, over the init
/// pass's rows but past the stub the hardware keeps resident; the host arms at q 4 * row.
pub const decoder_row = 6;

/// The syllables the decoder pass may take: P's rows up to 0x1000 (q0x4000) from decoder_row.
pub const budget = 4 * (0x1000 - decoder_row);

/// The program's decoder pass.
pub fn program(w: *std.Io.Writer, lib: []const u8, v: Variant) !void {
    for (libs) |f| try w.print(".include \"{s}/{s}.sm\"\n", .{ lib, f });
    try w.print(".include \"{s}/{s}.sm\"\n", .{ lib, v.hooks() });
    // the leaves first, so that every call's target stays within x00.ctl's 14 bits of
    // dsp_entry; the main code after them
    try w.writeAll(
        \\dsp_entry:
        \\        stream_on_at(OPUS_ON)
        \\        ldi s14, #1
        \\        jmp #ALWAYS, #0, opus_main
        \\        nop()
        \\        nop()
        \\
    );
    for (v.leaves()) |f| try w.print(".include \"{s}/{s}.sm\"\n", .{ lib, f });
    try w.writeAll(
        \\opus_main:
        \\        rd_pin()
        \\        cl_pin()
        \\
    );
    try w.print(".include \"{s}/{s}.sm\"\n", .{ lib, v.main() });
    try w.writeAll(
        \\        x17.halt
        \\        nop()                   ; the halt's two shadow bundles run: never what an
        \\        nop()                   ; older image left past this one (x17 handbook ch. 9)
        \\
    );
}

/// The leaves the podcast image places after its entry, ahead of the main code.
pub const leaves = Variant.podcast.leaves();

/// opus_packet's x17 image source: the init pass, then the decoder pass, its libraries from
/// `lib` (dsp/lib).
pub fn imageSource(gpa: std.mem.Allocator, w: *std.Io.Writer, lib: []const u8, v: Variant) !void {
    var st: h.emu.State = .{};
    defer st.deinit(gpa);
    try stageFor(&st, gpa, v);
    try w.writeAll("; opus_packet's image (dsp/opus_player.zig imageSource)\n");
    for (v.mapLines()) |l| try w.print(".map {s}\n", .{l});
    try aac.initPass(gpa, w, &st, 1, map.at("OPUS_ON"), null, decoder_row);
    try program(w, lib, v);
}
