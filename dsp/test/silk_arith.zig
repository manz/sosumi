//! dsp/lib/opus_silks.sm's arithmetic leaves against ref/opus/silk/wide.zig's exact forms:
//! sk_mul_sub (floor(a b / 2^15) rounded or floored down by p, the two-word products of
//! silk/SigProc_FIX.h) and sk_div_sub (silk_DIV32_16), over random and extreme operands.
const std = @import("std");
const h = @import("../harness.zig");

const testing = std.testing;

/// A program that calls `leaf` once on the registers the test sets, then halts.
pub fn progSrc(comptime leaf: []const u8) []const u8 {
    return
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.include "lib/opus_silk.sm"
    \\dsp_entry:
    \\        ldi s14, #1
    \\
    ++ "        callx(" ++ leaf ++ ")\n" ++
        \\        nop()
        \\        nop()
        \\        x17.halt
        \\.include "lib/opus_silks.sm"
        \\
    ;
}

pub fn w24(v: i64) u32 {
    return @as(u32, @truncate(@as(u64, @bitCast(v)))) & 0xFFFFFF;
}

pub fn sx(v: u32) i64 {
    return @as(i24, @bitCast(@as(u24, @truncate(v))));
}

/// Runs `prog` with s1.. = regs (caller deinits).
pub fn run(gpa: std.mem.Allocator, prog: []const u32, regs: []const i64) !h.emu.State {
    var st: h.emu.State = .{};
    for (regs, 1..) |v, i| st.s[i] = w24(v);
    _ = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 20);
    try testing.expect(st.halted);
    return st;
}

test "sk_mul_sub is floor(a b / 2^15) shifted down by p, exact" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, progSrc("sk_mul_sub"));
    defer gpa.free(prog);
    var prng = std.Random.DefaultPrng.init(61);
    const r = prng.random();
    const edge = [_]i32{ 0, 1, -1, 65535, 65536, -65536, 0x7FFFFFFF, std.math.minInt(i32), 1 << 30, -(1 << 30) };
    for (0..3000) |k| {
        const a: i32 = if (k < 100) edge[k % edge.len] else r.int(i32) >> r.uintLessThan(u5, 31);
        const b: i32 = if (k < 100) edge[(k / edge.len) % edge.len] else r.int(i32) >> r.uintLessThan(u5, 31);
        if (a == std.math.minInt(i32) and b == a) continue; // a b / 2^15 = 2^47: past the accumulator
        const p: u6 = 1 + r.uintLessThan(u6, 32);
        const rnd: i64 = @intFromBool(r.boolean());
        var st = try run(gpa, prog, &.{ a >> 16, a & 0xFFFF, b >> 16, b & 0xFFFF, p, rnd });
        defer st.deinit(gpa);
        const y: i128 = @divFloor(@as(i128, a) * b, 1 << 15);
        const want: i128 = @divFloor(y + (@as(i128, rnd) << (p - 1)), @as(i128, 1) << p);
        const w32: i32 = @truncate(want);
        errdefer std.debug.print("a {d} b {d} p {d} round {d}\n", .{ a, b, p, rnd });
        try testing.expectEqual(@as(i64, w32 >> 16), sx(st.s[1]));
        try testing.expectEqual(@as(i64, w32 & 0xFFFF), sx(st.s[2]));
        try testing.expectEqual(@as(i64, b >> 16), sx(st.s[3]));
        try testing.expectEqual(@as(i64, b & 0xFFFF), sx(st.s[4]));
        const hi: i128 = want >> 32;
        if (hi >= -(1 << 20) and hi < (1 << 20)) try testing.expectEqual(@as(i64, @intCast(hi)), sx(st.s[12]));
    }
}

test "sk_div_sub truncates a two-word value by a word" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, progSrc("sk_div_sub"));
    defer gpa.free(prog);
    var prng = std.Random.DefaultPrng.init(62);
    const r = prng.random();
    var n: usize = 0;
    while (n < 2000) {
        const d: i32 = (r.int(i32) >> r.uintLessThan(u5, 31)) >> 10;
        if (d == 0) continue;
        const a: i32 = r.int(i32) >> r.uintLessThan(u5, 31);
        const q = @divTrunc(@as(i64, a), d);
        if (q >= (1 << 23) or q < -(1 << 23)) continue;
        var st = try run(gpa, prog, &.{ 0, a >> 16, a & 0xFFFF, d });
        defer st.deinit(gpa);
        errdefer std.debug.print("a {d} d {d}\n", .{ a, d });
        try testing.expectEqual(q, sx(st.s[1]));
        n += 1;
    }
}
