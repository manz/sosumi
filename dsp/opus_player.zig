//! The Opus program's x17 image (specs/opus.md, "sm1 program"): one init pass carrying the
//! ring's header and the tables as .xdata and .ydata, then the decoder pass.
const std = @import("std");
const h = @import("harness.zig");
const map = @import("map.zig");
const aac = @import("aac_player.zig");

/// The libraries the decoder pass includes, in order.
pub const libs = [_][]const u8{ "bitcore", "stream", "mem", "ring", "opus_map", "opus_rd", "opus" };

/// ec_tell_frac's thresholds (RFC 6716 4.1.6, libopus entcode.c).
pub const tell_corr = [8]i24{ 35733, 38967, 42495, 46340, 50535, 55109, 60097, 65535 };

/// Everything the program reads before writing: the ring's header, one slot of 960 stereo
/// frames, and the tables.
pub fn stage(st: *h.emu.State, gpa: std.mem.Allocator) !void {
    try h.stageRing(st, gpa, 1, map.at("OUT_LEN"));
    try h.putAllX(st, gpa, map.at("RD_CORR"), &tell_corr);
}

/// The program's decoder pass.
pub fn program(w: *std.Io.Writer, lib: []const u8) !void {
    for (libs) |f| try w.print(".include \"{s}/{s}.sm\"\n", .{ lib, f });
    try w.writeAll(
        \\dsp_entry:
        \\        stream_on_at(OPUS_ON)
        \\        ldi s14, #1
        \\        opus_packet()
        \\        x17.halt
        \\
    );
    try w.print(".include \"{s}/opus_rds.sm\"\n", .{lib});
}

/// opus_packet's x17 image source: the init pass, then the decoder pass, its libraries from
/// `lib` (dsp/lib).
pub fn imageSource(gpa: std.mem.Allocator, w: *std.Io.Writer, lib: []const u8) !void {
    var st: h.emu.State = .{};
    defer st.deinit(gpa);
    try stage(&st, gpa);
    try w.writeAll("; opus_packet's image (dsp/opus_player.zig imageSource)\n");
    try aac.initPass(gpa, w, &st, 1, map.at("OPUS_ON"), 3);
    try program(w, lib);
}
