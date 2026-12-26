//! dsp/lib/opus.sm's packet path: the in-band length, the bytes into Y:PKT, the TOC and
//! framing, one output slot per packet (specs/opus.md, "sm1 program").
const std = @import("std");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const player = @import("../opus_player.zig");
const pk = @import("opus_pkts.zig");

const testing = std.testing;

fn assembleProgram(gpa: std.mem.Allocator) ![]u32 {
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    try player.program(&src.writer, "lib", .podcast);
    return h.assemble(gpa, src.written());
}

/// Runs one packet (its length at Y:0xFD86, then `data` on the stream) and returns the slot's
/// length in words.
fn run(gpa: std.mem.Allocator, st: *h.emu.State, prog: []const u32, data: []const u8) !u32 {
    try st.hostPutY(gpa, player.host_len, @intCast(data.len));
    try h.stagePacket(gpa, st, data);
    _ = h.emu.runFrom(gpa, st, prog, 0, 1 << 24) catch |e| {
        std.debug.print("{s}: {d} bytes, toc {x}\n", .{ @errorName(e), data.len, if (data.len > 0) data[0] else 0 });
        return e;
    };
    testing.expect(st.halted) catch |e| {
        std.debug.print("not halted: {d} bytes, toc {x}\n", .{ data.len, if (data.len > 0) data[0] else 0 });
        return e;
    };
    return st.getY(map.at("RING_E") + 1) orelse 0xDEAD;
}

test "opus_packet stores the packet and gives one slot of its length" {
    const gpa = testing.allocator;
    const prog = try assembleProgram(gpa);
    defer gpa.free(prog);
    var st: h.emu.State = .{ .map = player.monoTable() };
    defer st.deinit(gpa);
    try player.stage(&st, gpa);
    try h.putY(&st, gpa, map.at("OPUS_ON"), 0);

    const pkts = try pk.split(gpa, @embedFile("modes.pkts"));
    defer gpa.free(pkts);
    for (pkts[0..20]) |p| {
        try testing.expectEqual(@as(u32, 960), try run(gpa, &st, prog, p));
        try testing.expectEqual(@as(u32, @intCast(p.len)), st.getY(map.at("OPK_LEN")).?);
        try testing.expectEqual(@as(u32, 960), st.getY(map.at("OPK_FS")).?);
        try testing.expectEqual(@as(u32, 1), st.getY(map.at("OPK_NF")).?);
        for (0..p.len) |i| {
            const w = st.getY(map.at("PKT") + @as(u32, @intCast(i / 2))).?;
            try testing.expectEqual(p[i], @as(u8, @truncate(if (i & 1 == 0) w >> 8 else w)));
        }
    }
    // the framings and sizes of RFC 6716 3 (frame size x frames, at most a slot; else 20 ms)
    const cases = [_]struct { data: []const u8, words: u32, st: u32 }{
        .{ .data = &.{ 16 << 3, 0xAA }, .words = 120, .st = 3 }, // CELT NB 2.5 ms of one byte: lost
        .{ .data = &.{ 16 << 3, 0xAA, 0x55 }, .words = 120, .st = 4 }, // of two: decoded
        .{ .data = &.{ 19 << 3 | 1, 1, 2 }, .words = 1920, .st = 3 }, // CELT 20 ms x 2: a full slot
        .{ .data = &.{ 12 << 3 | 2, 0 }, .words = 960, .st = 3 }, // hybrid SWB 10 ms x 2
        .{ .data = &.{ 0 << 3 | 3, 2 }, .words = 960, .st = 3 }, // SILK NB 10 ms x 2
        .{ .data = &.{3 << 3}, .words = 960, .st = 3 }, // SILK 60 ms: over a slot, 20 ms
        .{ .data = &.{ 17 << 3 | 3, 0x03, 0, 0 }, .words = 3 * 240, .st = 3 }, // CELT 5 ms x 3
        .{ .data = &.{17 << 3 | 3}, .words = 960, .st = 2 }, // code 3 without its count
        .{ .data = &.{}, .words = 960, .st = 2 }, // empty
    };
    for (cases) |c| {
        errdefer std.debug.print("case toc {x}\n", .{if (c.data.len > 0) c.data[0] else 0});
        const words = try run(gpa, &st, prog, c.data);
        testing.expectEqual(c.words, words) catch |e| {
            std.debug.print("toc {x}: {d} words\n", .{ if (c.data.len > 0) c.data[0] else 0, words });
            return e;
        };
        try testing.expectEqual(c.st, st.getY(map.at("OPK_ST")).?);
    }
    // a packet over PKT_MAX is read through and dropped: the next one still frames
    const long: [1400]u8 = @splat(16 << 3);
    _ = try run(gpa, &st, prog, &long);
    try testing.expectEqual(@as(u32, 1), st.getY(map.at("OPK_ST")).?);
    try testing.expectEqual(@as(u32, 120), try run(gpa, &st, prog, &.{ 16 << 3, 0xAA, 0x55 }));
    try testing.expectEqual(@as(u32, 4), st.getY(map.at("OPK_ST")).?);
}

test "opus_packet reads no word that the init pass and the host leave unset" {
    // the device keeps SRAM across images (silicon: leftovers read as state), so every X and
    // Y word the program reads must be set by the init pass (stage), the host or the program,
    // from each clip's first packet on
    const gpa = testing.allocator;
    const mono = [_][]const u8{ "modes.pkts", "silk_nb.pkts", "celt_lm0.pkts" };
    try unsetReads(gpa, .podcast, &mono);
    try unsetReads(gpa, .music, &(mono ++ [_][]const u8{ "celt_st24.pkts", "celt_st64.pkts", "celt_st128.pkts", "celt_stsm.pkts", "celt_stpan.pkts", "celt_stloud.pkts" }));
}

fn unsetReads(gpa: std.mem.Allocator, v: player.Variant, comptime files: []const []const u8) !void {
    const prog = try player.variantSites(gpa, v, null);
    defer gpa.free(prog);
    inline for (files) |file| {
        var st: h.emu.State = .{ .map = player.tableFor(v) };
        defer st.deinit(gpa);
        try player.stageFor(&st, gpa, v);
        try h.putY(&st, gpa, map.at("OPUS_ON"), 0);
        for (0..2) |k| try h.putY(&st, gpa, map.at("RING_E") + @as(u32, @intCast(k)), 0);
        try st.hostPutY(gpa, map.at("HOST_ST"), 0); // the host's status word
        var unset: h.emu.UnsetReads = .{};
        st.unset_reads = &unset;
        const pkts = try pk.split(gpa, @embedFile(file));
        defer gpa.free(pkts);
        for (pkts[0..@min(pkts.len, 40)]) |p| _ = try run(gpa, &st, prog, p);
        testing.expect(unset.x == 0 and unset.y == 0) catch |e| {
            std.debug.print("{s} {s}: unset reads X {d} (first {?x}), Y {d} (first {?x})\n", .{ @tagName(v), file, unset.x, unset.first_x, unset.y, unset.first_y });
            return e;
        };
    }
}

/// The slots a clip's first 40 packets publish, from a fresh state, X and Y words nothing set
/// reading as junk from `seed` when set (x17's poison: SRAM a former image left).
fn clipSlots(gpa: std.mem.Allocator, v: player.Variant, prog: []const u32, pkts: []const []const u8, seed: ?u64) ![]u32 {
    var st: h.emu.State = .{ .map = player.tableFor(v) };
    defer st.deinit(gpa);
    st.poison = seed;
    try player.stageFor(&st, gpa, v);
    try h.putY(&st, gpa, map.at("OPUS_ON"), 0);
    for (0..2) |k| try h.putY(&st, gpa, map.at("RING_E") + @as(u32, @intCast(k)), 0);
    try st.hostPutY(gpa, map.at("HOST_ST"), 0); // the host's status word
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    for (pkts[0..@min(pkts.len, 40)]) |p| {
        const n = try run(gpa, &st, prog, p);
        for (0..n) |i| try out.append(gpa, st.getY(map.at("OUT") + @as(u32, @intCast(i))) orelse 0xDEAD);
    }
    return out.toOwnedSlice(gpa);
}

test "opus_packet's output does not depend on memory the init pass leaves" {
    try poisoned(.podcast, &.{ "modes.pkts", "silk_nb.pkts", "celt_lm0.pkts" });
}

test "the music image's output does not depend on memory the init pass leaves" {
    try poisoned(.music, &.{ "celt_st24.pkts", "celt_st128.pkts", "celt_stsm.pkts", "celt_stpan.pkts" });
}

fn poisoned(v: player.Variant, comptime files: []const []const u8) !void {
    const gpa = testing.allocator;
    const prog = try player.variantSites(gpa, v, null);
    defer gpa.free(prog);
    inline for (files) |file| {
        const pkts = try pk.split(gpa, @embedFile(file));
        defer gpa.free(pkts);
        const clean = try clipSlots(gpa, v, prog, pkts, null);
        defer gpa.free(clean);
        try testing.expect(std.mem.indexOfNone(u32, clean, &.{ 0, 0xDEAD }) != null); // sound, not silence
        for ([_]u64{ 1, 0x5EED, 0xDEADBEEF }) |seed| {
            const junk = try clipSlots(gpa, v, prog, pkts, seed);
            defer gpa.free(junk);
            testing.expectEqualSlices(u32, clean, junk) catch |e| {
                std.debug.print("{s} {s}: poison seed {x}\n", .{ @tagName(v), file, seed });
                return e;
            };
        }
    }
}

test "nothing an older program left past the image runs" {
    // the halt's two shadow bundles run (x17 handbook ch. 9); two of the zero words that end an
    // x17 image are 14 syllables, past its 8 zeros and into what the last image left in P
    const gpa = testing.allocator;
    const old = try player.variantSites(gpa, .podcast, null);
    defer gpa.free(old);
    const prog = try player.variantSites(gpa, .music, null);
    defer gpa.free(prog);
    const pkts = try pk.split(gpa, @embedFile("celt_st64.pkts"));
    defer gpa.free(pkts);
    const clean = try clipSlots(gpa, .music, prog, pkts[0..4], null);
    defer gpa.free(clean);
    const full = try gpa.alloc(u32, prog.len + 64);
    defer gpa.free(full);
    for (0..16) |shift| {
        @memcpy(full[0..prog.len], prog);
        for (full[prog.len..], prog.len..) |*w, k| w.* = if (k < prog.len + 8) 0 else old[k + shift];
        const got = try clipSlots(gpa, .music, full, pkts[0..4], null);
        defer gpa.free(got);
        try testing.expectEqualSlices(u32, clean, got);
    }
}

/// Whether a bundle's text loads a head immediate (fact 1206: an x03.acp on A0 in the next
/// bundle sees A0 = that immediate on silicon).
fn headImmediate(text: []const u8) bool {
    const t = std.mem.trim(u8, text, " \t");
    const end = std.mem.indexOfAny(u8, t, " \t") orelse t.len;
    const m = t[0..end];
    for ([_][]const u8{ "lde", "ldi", "lda", "rimm", "x18.rimm" }) |n| if (std.mem.eql(u8, m, n)) return true;
    return false;
}

fn acpA0(text: []const u8) bool {
    const t = std.mem.trim(u8, text, " \t");
    if (!std.mem.startsWith(u8, t, "x03.acp ")) return false;
    var it = std.mem.tokenizeAny(u8, t["x03.acp ".len..], ", \t");
    _ = it.next();
    const base = it.next() orelse return false;
    return std.mem.eql(u8, base, "A0");
}

test "no x03.acp on A0 runs right after a head immediate (fact 1206)" {
    const gpa = testing.allocator;
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    try player.program(&src.writer, "lib", .podcast);
    var sites: std.ArrayList(h.Site) = .empty;
    defer sites.deinit(gpa);
    const prog = try h.assembleSites(gpa, src.written(), &sites);
    defer gpa.free(prog);
    // the bundles in program order, by first syllable
    var at: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer at.deinit(gpa);
    for (sites.items, 0..) |s, k| try at.put(gpa, s.pc, k);
    var bad: usize = 0;
    var acps: usize = 0;
    for (sites.items, 0..) |s, k| {
        if (!acpA0(s.text.get())) continue;
        acps += 1;
        if (k > 0 and headImmediate(sites.items[k - 1].text.get())) {
            std.debug.print("x03.acp at q{d} ({s}:{d}) after {s}\n", .{ s.pc, s.file.get(), s.line, sites.items[k - 1].text.get() });
            bad += 1;
        }
    }
    // jmps landing on one: the bundle before is the jmp's second delay slot
    for (sites.items, 0..) |s, k| {
        const w = prog[s.pc];
        if (w & 0xE000001F != 0x4000000B) continue; // jmp (x17 ISA)
        const off: i32 = @as(i32, @bitCast((w >> 5 & 0xFFFF) << 16)) >> 16;
        const target: u32 = @intCast(@as(i32, @intCast(s.pc)) + off);
        const t = at.get(target) orelse continue;
        if (!acpA0(sites.items[t].text.get()) or k + 2 >= sites.items.len) continue;
        if (headImmediate(sites.items[k + 2].text.get())) {
            std.debug.print("x03.acp at q{d} reached by the jmp at q{d} after {s}\n", .{ target, s.pc, sites.items[k + 2].text.get() });
            bad += 1;
        }
    }
    try testing.expect(acps > 0);
    try testing.expectEqual(@as(usize, 0), bad);
}
