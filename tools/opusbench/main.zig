//! Bundles a packet of an Opus image over packet files, against the twin, with the libraries read
//! from a directory at run time so an edit needs no rebuild:
//!     opusbench LIBDIR podcast|music [--prof=mean|worst] [--max=N] in.pkts..
//! Each file prints one SUM line. --prof adds PR lines (pc|bundles|file|line|call file|call
//! line|text), of the whole file or of its worst packet.
const std = @import("std");
const opus = @import("opus");
const dsp = @import("dsp");
const asm_mod = @import("asm");

const Dir = struct { io: std.Io, path: []const u8 };

fn load(ctx: ?*anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror!?[]u8 {
    const d: *Dir = @ptrCast(@alignCast(ctx.?));
    const p = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ d.path, std.fs.path.basename(path) });
    defer gpa.free(p);
    return try std.Io.Dir.cwd().readFileAlloc(d.io, p, gpa, .limited(1 << 24));
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) {
        std.debug.print("usage: opusbench LIBDIR podcast|music [--prof=mean|worst] [--max=N] in.pkts..\n", .{});
        std.process.exit(2);
    }
    var dir: Dir = .{ .io = io, .path = args[1] };
    const v = std.meta.stringToEnum(dsp.opus.Variant, args[2]) orelse return error.Variant;
    var prof: enum { off, mean, worst } = .off;
    var max: usize = std.math.maxInt(usize);
    var sites: std.ArrayList(asm_mod.Site) = .empty;
    var src: std.Io.Writer.Allocating = .init(gpa);
    try dsp.opus.program(&src.writer, "lib", v);
    const prog = switch (try asm_mod.assembleFileWith(gpa, src.written(), .{ .path = "t.sm", .loader = .{ .ctx = &dir, .load = load }, .sites = &sites })) {
        .ok => |p| p,
        .err => |fe| {
            std.debug.print("line {d}: {s}: {s}\n", .{ fe.line, fe.lineText(), fe.diag.msg_buf[0..fe.diag.msg_len] });
            return error.Assemble;
        },
    };
    const chans: u8 = if (v == .music) 2 else 1;
    for (args[3..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--prof=")) {
            prof = std.meta.stringToEnum(@TypeOf(prof), arg["--prof=".len..]) orelse return error.Profile;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--max=")) {
            max = try std.fmt.parseUnsigned(usize, arg["--max=".len..], 10);
            continue;
        }
        const file = try std.Io.Dir.cwd().readFileAlloc(io, arg, gpa, .limited(1 << 30));
        defer gpa.free(file);
        const counts = try gpa.alloc(u64, prog.len);
        const before = try gpa.alloc(u64, prog.len);
        const worst = try gpa.alloc(u64, prog.len);
        defer for ([_][]u64{ counts, before, worst }) |s| gpa.free(s);
        for ([_][]u64{ counts, before, worst }) |s| @memset(s, 0);
        var player = try dsp.opus.Player.initFor(gpa, prog, v);
        defer player.deinit();
        if (prof != .off) player.profile(counts);
        const twin = try gpa.create(opus.decoder.Decoder);
        defer gpa.destroy(twin);
        twin.* = opus.decoder.Decoder.init(@intCast(chans));
        var want: [2 * opus.decoder.max_frame]i16 = undefined;
        var at: usize = 0;
        var n: usize = 0;
        var bad: usize = 0;
        var first: usize = 0;
        var top: u64 = 0;
        var top_k: usize = 0;
        var total: u64 = 0;
        while (at + 4 <= file.len and n < max) : (n += 1) {
            const len = std.mem.readInt(u32, file[at..][0..4], .little);
            const pkt = file[at + 4 ..][0..len];
            at += 4 + len;
            if (prof == .worst) @memcpy(before, counts);
            const b0 = player.host.state.bundles_total;
            const got = try player.feed(gpa, pkt);
            const b = player.host.state.bundles_total - b0;
            total += b;
            if (b > top) {
                top = b;
                top_k = n;
                if (prof == .worst) for (worst, counts, before) |*w, c, o| {
                    w.* = c - o;
                };
            }
            const m = try twin.decode(pkt, &want);
            if (!std.mem.eql(i16, want[0 .. chans * m], got)) {
                if (bad == 0) first = n;
                bad += 1;
            }
        }
        std.debug.print("SUM {s} packets {d} bad {d} (first {d}) mean {d} worst {d} at {d} syllables {d}\n", .{ std.fs.path.basename(arg), n, bad, first, total / @max(1, n), top, top_k, prog.len });
        const c = if (prof == .worst) worst else counts;
        if (prof != .off) for (sites.items) |*s| if (c[s.pc] != 0) {
            std.debug.print("PR {d}|{d}|{s}|{d}|{s}|{d}|{s}\n", .{ s.pc, c[s.pc], s.file.get(), s.line, s.call_file.get(), s.call_line, s.text.get() });
        };
    }
}
