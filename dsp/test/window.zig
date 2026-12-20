//! dsp/lib/window.sm against its twin, ref/dsp/aac/window.zig `block` and `synth`: every window
//! sequence, every pair of shapes, from the twin's shared sine table and KBD rises (ISO/IEC 14496-3
//! 4.6.11.3.3, windowing and block switching).
const std = @import("std");
const ref = @import("ref");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../aac_player.zig");

const W = ref.dsp.aac.window;
const Word = ref.dsp.ops.Word;
const testing = std.testing;

const t_at = 0x0000;
const b_at = 0x0800;
// eight_short: B is WIN_T (win_send calls wo_sub), so T moves up
const ts_at = 0x0800;
const bs_at = 0x0000;
const ovl_at = 0x1000;
const pcm_at = map.at("OUTY");
const u_at = 0x0800; // win_lfuse's u (the only_long cases' B is unused)
const lib = ".include \"lib/bits.sm\"\n.include \"lib/mem.sm\"\n.include \"lib/imdct.sm\"\n.include \"lib/window.sm\"\ndsp_entry:\n        bits_init()\n        {s}\n        x17.halt\n.include \"lib/winsubs.sm\"\n";

fn subcall(seq: ref.aac.ics.WindowSequence) []const u8 {
    return switch (seq) {
        .only_long => std.fmt.comptimePrint("rimm R6, #2\n        win_long({d}, {d})", .{ t_at, u_at }),
        .long_start => std.fmt.comptimePrint("rimm R6, #2\n        win_start({d})", .{t_at}),
        .long_stop => std.fmt.comptimePrint("rimm R6, #2\n        win_stop({d})", .{t_at}),
        .eight_short => comptime blk: {
            var c: []const u8 = std.fmt.comptimePrint("rimm R6, #2\n        win_sinit({d})\n", .{bs_at});
            for (0..8) |w| c = c ++ std.fmt.comptimePrint("        win_sone({d})\n", .{ts_at + 256 * w});
            break :blk c ++ std.fmt.comptimePrint("        win_send({d})", .{bs_at});
        },
    };
}

test "the window macros window, overlap and clamp as the twin's block and synth" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x3D2);
    const rnd = prng.random();
    const seqs = [_]ref.aac.ics.WindowSequence{ .only_long, .long_start, .long_stop, .eight_short };
    var clipped: usize = 0;
    for (seqs) |seq| {
        const src = try std.fmt.allocPrint(gpa, lib, .{subcall(seq)});
        defer gpa.free(src);
        const prog = try h.assemble(gpa, src);
        defer gpa.free(prog);
        for (0..2) |prev| for (0..2) |cur| for (0..3) |run| {
            // run 0 quiet, 1 loud enough to clip both ways, 2 silence over an overlap at the
            // clamp's rounding edges
            const amp: Word = if (run == 0) 1 << 20 else (1 << 23) - 1;
            var t: [2048]Word = undefined;
            for (&t) |*v| v.* = if (run == 2) 0 else rnd.intRangeAtMost(Word, -amp, amp);
            var st: W.State = .{ .prev_shape = @intCast(prev) };
            for (&st.overlap, 0..) |*v, n| v.* = if (run == 2)
                (if (n % 2 == 0) (32767 << 5) + 15 + @as(Word, @intCast(n % 4)) else -(32768 << 5) - 16 - @as(Word, @intCast(n % 4)))
            else
                rnd.intRangeAtMost(Word, -(1 << 21), 1 << 21);

            var state = h.emu.State{};
            defer state.deinit(gpa);
            const short = seq == .eight_short;
            try h.putAllX(&state, gpa, if (short) ts_at else t_at, &t);
            try player.stageWindows(&state, gpa);
            try h.putAllX(&state, gpa, ovl_at, &st.overlap);
            try h.putY(&state, gpa, map.at("WIN_OVL"), ovl_at);
            try h.putY(&state, gpa, map.at("WIN_PCM"), pcm_at - 1); // stride 2, every other word
            try h.putY(&state, gpa, map.at("WIN_R"), @intCast(prev));
            try h.putY(&state, gpa, map.at("WIN_F"), @intCast(cur));
            try h.putY(&state, gpa, map.at("IM_FSH"), 0); // the fold done: T holds it
            // B starts as garbage: every word must be written
            for (0..2048) |k| try h.putX(&state, gpa, @as(u32, if (short) bs_at else b_at) + @as(u32, @intCast(k)), 0x5A5A5A);

            var buf: [2048]Word = undefined;
            const in: W.Imdct = if (seq == .eight_short) .{ .short = @ptrCast(&t) } else .{ .long = &t };
            W.block(@intCast(prev), @intCast(cur), seq, in, &buf);
            var pcm: [1024]i16 = undefined;
            W.synth(&st, @intCast(cur), &buf, &pcm);
            _ = try h.emu.runFrom(gpa, &state, prog, 0, 1 << 23);
            try testing.expect(state.halted);

            for (pcm, st.overlap, 0..) |p, o, n| {
                if (p == 32767 or p == -32768) clipped += 1;
                try testing.expectEqual(@as(u32, @as(u16, @bitCast(p))), (state.getY(pcm_at + 2 * @as(u32, @intCast(n))) orelse 0xDEAD) & 0xFFFF);
                try testing.expectEqual(@as(u32, @as(u24, @bitCast(o))), state.readX(ovl_at + @as(u32, @intCast(n))) orelse 0xDEAD);
            }
        };
    }
    try testing.expect(clipped > 1000);
}

/// The long fold (ref/dsp/aac/imdct.zig `imdct`) of u by a right shift n: t[k] = shiftSat(+-u, -n).
fn fold(u: *const [1024]Word, n: u5, t: *[2048]Word) void {
    const ops = ref.dsp.ops;
    for (t, 0..) |*o, k| {
        const m = k + 512;
        const v: Word = if (m < 1024) u[m] else if (m < 2048) ops.sub(0, u[2047 - m]) else ops.sub(0, u[m - 2048]);
        o.* = if (n == 0) v else ops.rshr(v, n);
    }
}

/// Word k of a u full of rounding ties at shift n (both signs), and the 24-bit extremes.
fn tie(k: usize, n: u5) Word {
    const half: i64 = if (n == 0) 0 else @as(i64, 1) << (n - 1);
    const v: i64 = switch (k % 4) {
        0 => (@as(i64, @intCast(k % 5)) << n) + half,
        1 => -(@as(i64, @intCast(k % 5)) << n) - half,
        2 => (1 << 23) - 1,
        else => -(1 << 23) + 1,
    };
    return @intCast(std.math.clamp(v, -(1 << 23) + 1, (1 << 23) - 1));
}

test "win_long folds u as it windows when the IMDCT leaves it the fold" {
    const gpa = testing.allocator;
    const src = try std.fmt.allocPrint(gpa, lib, .{subcall(.only_long)});
    defer gpa.free(src);
    const prog = try h.assemble(gpa, src);
    defer gpa.free(prog);
    var prng = std.Random.DefaultPrng.init(0x5F0);
    const rnd = prng.random();
    // n 0 .. 23; u up to the IMDCT's 2^22.9 bound, ties at every shift, and the extremes
    for ([_]u5{ 0, 1, 2, 5, 9, 14, 22, 23 }) |n| for (0..2) |run| {
        var u: [1024]Word = undefined;
        for (&u, 0..) |*v, k| v.* = switch (run) {
            0 => rnd.intRangeAtMost(Word, -(1 << 22) - (1 << 21), (1 << 22) + (1 << 21)),
            else => tie(k, n),
        };
        var t: [2048]Word = undefined;
        fold(&u, n, &t);
        var st: W.State = .{ .prev_shape = 0 };
        for (&st.overlap) |*v| v.* = rnd.intRangeAtMost(Word, -(1 << 21), 1 << 21);

        var state = h.emu.State{};
        defer state.deinit(gpa);
        try h.putAllX(&state, gpa, u_at, &u);
        try player.stageWindows(&state, gpa);
        try h.putAllX(&state, gpa, ovl_at, &st.overlap);
        try h.putY(&state, gpa, map.at("WIN_OVL"), ovl_at);
        try h.putY(&state, gpa, map.at("WIN_PCM"), pcm_at - 1);
        try h.putY(&state, gpa, map.at("WIN_R"), 0);
        try h.putY(&state, gpa, map.at("WIN_F"), 0);
        try h.putY(&state, gpa, map.at("IM_FSH"), @as(i32, n) + 1);

        var buf: [2048]Word = undefined;
        W.block(0, 0, .only_long, .{ .long = &t }, &buf);
        var pcm: [1024]i16 = undefined;
        W.synth(&st, 0, &buf, &pcm);
        _ = try h.emu.runFrom(gpa, &state, prog, 0, 1 << 23);
        try testing.expect(state.halted);
        for (pcm, st.overlap, 0..) |p, o, k| {
            try testing.expectEqual(@as(u32, @as(u16, @bitCast(p))), (state.getY(pcm_at + 2 * @as(u32, @intCast(k))) orelse 0xDEAD) & 0xFFFF);
            try testing.expectEqual(@as(u32, @as(u24, @bitCast(o))), state.readX(ovl_at + @as(u32, @intCast(k))) orelse 0xDEAD);
        }
        // PCM[-1] and PCM[1024] untouched
        try testing.expectEqual(@as(?u32, null), state.getY(pcm_at - 2));
        try testing.expectEqual(@as(?u32, null), state.getY(pcm_at + 2048));
    };
}
