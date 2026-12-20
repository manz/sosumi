//! dsp/lib/opus_rd.sm against the oracle's range decoder (ref/opus/range.zig): every symbol
//! operation the oracle makes on real packets, replayed in order by a driver on sm1, with the
//! result and rng, val after each compared (RFC 6716 4.1).
const std = @import("std");
const opus = @import("opus");
const h = @import("../harness.zig");
const map = @import("../map.zig");
const pk = @import("opus_pkts.zig");

const range = opus.range;
const testing = std.testing;

/// The ops of one decoder instance, from its init on.
const Instance = struct {
    buf: []const u8,
    ops: std.ArrayList(range.Op) = .empty,
};

const Collector = struct {
    gpa: std.mem.Allocator,
    list: std.ArrayList(Instance) = .empty,
    failed: bool = false,

    fn f(ctx: *anyopaque, op: range.Op) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        self.add(op) catch {
            self.failed = true;
        };
    }

    fn add(self: *Collector, op: range.Op) !void {
        if (op.kind == .init) {
            try self.list.append(self.gpa, .{ .buf = try self.gpa.dupe(u8, op.buf) });
            return;
        }
        // the latest instance on this buffer
        var i = self.list.items.len;
        while (i > 0) {
            i -= 1;
            const in = &self.list.items[i];
            if (in.buf.len == op.buf.len and std.mem.eql(u8, in.buf, op.buf)) {
                var o = op;
                o.buf = in.buf;
                // the table up to its 0, copied: some live on the oracle's stack
                if (op.table) |t| o.table = try self.gpa.dupe(u8, t[0 .. std.mem.indexOfScalar(u8, t, 0).? + 1]);
                return in.ops.append(self.gpa, o);
            }
        }
        return error.NoInstance;
    }

    fn deinit(self: *Collector) void {
        for (self.list.items) |*in| {
            self.gpa.free(in.buf);
            for (in.ops.items) |op| if (op.table) |t| self.gpa.free(t);
            in.ops.deinit(self.gpa);
        }
        self.list.deinit(self.gpa);
    }
};

/// The driver: per op, X:[5 i ..] = kind, a, b, c, storage (kind 0 ends); X:[OUTB + 6 i ..] =
/// s1, s2, rng (h, l), val (h, l) after it.
const driver =
    \\.include "lib/bitcore.sm"
    \\.include "lib/mem.sm"
    \\.include "lib/opus_map.sm"
    \\.include "lib/opus_rd.sm"
    \\.const OUTB = 0x0C00
    \\.macro is(k, L) {
    \\        ldi s4, #k
    \\        alu s4, s9, s4, #OP_SUB
    \\        ptst p3, s0, #EQ4, #PTST
    \\        jmp #3, #3, L
    \\        nop()
    \\        nop()
    \\}
    \\dsp_entry:
    \\        ldi s14, #1
    \\        rd_pin()
    \\        ldi s15, #0
    \\loop:   alu s1, s15, s15, #OP_ADD
    \\        alu s1, s1, s1, #OP_ADD
    \\        alu s1, s1, s15, #OP_ADD
    \\        amov_e(2, s1)
    \\        pk(s9, A4, s0, s0, s0, 0, s0, s0, 0, 0)
    \\        pk(s6, A4, s0, s0, s0, 0, s0, s0, 0, 0)
    \\        pk(s7, A4, s0, s0, s0, 0, s0, s0, 0, 0)
    \\        pk(s8, A4, s0, s0, s0, 0, s0, s0, 0, 0)
    \\        pk(s10, A4, s0, s0, s0, 0, s0, s0, 0, 0)
    \\        xput(RS_STOR, s10)
    \\        alu s4, s9, s0, #OP_ADD
    \\        ptst p3, s0, #EQ4, #PTST
    \\        jmp #3, #3, fin
    \\        nop()
    \\        nop()
    \\        is(1, k_init)
    \\        is(2, k_logp)
    \\        is(3, k_icdf)
    \\        is(5, k_dec)
    \\        is(6, k_decb)
    \\        is(7, k_upd)
    \\        is(8, k_bits)
    \\        is(9, k_uint)
    \\        is(10, k_lap)
    \\        is(11, k_tell)
    \\        is(12, k_tellf)
    \\        x17.halt
    \\k_init: subcall(rd_init_sub)
    \\        jmp #ALWAYS, #0, done
    \\        nop()
    \\        nop()
    \\k_logp: subcall(rd_logp_sub)
    \\        jmp #ALWAYS, #0, done
    \\        nop()
    \\        nop()
    \\k_icdf: subcall(rd_icdf_sub)
    \\        jmp #ALWAYS, #0, done
    \\        nop()
    \\        nop()
    \\k_dec:  subcall(rd_dec_sub)
    \\        jmp #ALWAYS, #0, done
    \\        nop()
    \\        nop()
    \\k_decb: subcall(rd_decb_sub)
    \\        jmp #ALWAYS, #0, done
    \\        nop()
    \\        nop()
    \\k_upd:  subcall(rd_upd_sub)
    \\        jmp #ALWAYS, #0, done
    \\        nop()
    \\        nop()
    \\k_bits: subcall(rd_bits_sub)
    \\        jmp #ALWAYS, #0, done
    \\        nop()
    \\        nop()
    \\k_tell: subcall(rd_tell_sub)
    \\        jmp #ALWAYS, #0, done
    \\        nop()
    \\        nop()
    \\k_tellf: subcall(rd_tellf_sub)
    \\        jmp #ALWAYS, #0, done
    \\        nop()
    \\        nop()
    \\k_uint: subcall(rd_uint_sub)
    \\        jmp #ALWAYS, #0, done
    \\        nop()
    \\        nop()
    \\k_lap:  subcall(rd_lap_sub)
    \\done:   alu s3, s15, s15, #OP_ADD
    \\        alu s4, s3, s3, #OP_ADD
    \\        alu s3, s3, s4, #OP_ADD
    \\        ldi s4, #OUTB
    \\        alu s3, s3, s4, #OP_ADD
    \\        amov_e(2, s3)
    \\        pks(1, A4, 0, s0, s0, 0)
    \\        pks(2, A4, 0, s0, s0, 0)
    \\        x16.aset #1, #RS
    \\        pk(s3, A3, s0, s0, s0, 0, s0, s0, 0, 0)
    \\        pk(s5, A3, s0, s0, s0, 0, s0, s0, 0, 0)
    \\        pk(s6, A3, s0, s0, s0, 0, s0, s0, 0, 0)
    \\        pk(s7, A3, s0, s0, s0, 0, s0, s0, 0, 0)
    \\        pks(3, A4, 0, s0, s0, 0)
    \\        pks(5, A4, 0, s0, s0, 0)
    \\        pks(6, A4, 0, s0, s0, 0)
    \\        pks(7, A4, 0, s0, s0, 0)
    \\        jmp #ALWAYS, #0, loop
    \\        alu s15, s15, s14, #OP_ADD
    \\        nop()
    \\fin:    x17.halt
    \\.include "lib/opus_rds.sm"
    \\
;

const max_ops = 480;
const outb = 0x0C00;

fn sw(v: u32) i24 {
    return @bitCast(@as(u24, @truncate(v)));
}

fn kindCode(k: range.OpKind) u32 {
    return switch (k) {
        .init => 1,
        .logp => 2,
        .icdf => 3,
        .icdf16 => 4,
        .decode => 5,
        .decode_bin => 6,
        .update => 7,
        .bits => 8,
        .uint => 9,
        .laplace => 10,
        .tell => 11,
        .tell_frac => 12,
    };
}

fn w24(v: u32) u32 {
    return v & 0xFFFFFF;
}

/// Runs one instance's ops on sm1; returns the ops checked.
fn replay(gpa: std.mem.Allocator, prog: []const u32, in: *const Instance) !usize {
    var st = h.emu.State{};
    defer st.deinit(gpa);
    // the frame at PKT, two bytes a word
    var j: usize = 0;
    while (j < in.buf.len) : (j += 2) {
        const hi: i32 = in.buf[j];
        const lo: i32 = if (j + 1 < in.buf.len) in.buf[j + 1] else 0;
        try h.putY(&st, gpa, map.at("PKT") + @as(u32, @intCast(j / 2)), hi << 8 | lo);
    }
    try h.putX(&st, gpa, map.at("RS_FB"), 0);
    for (@import("../opus_player.zig").tell_corr, 0..) |v, k| try h.putY(&st, gpa, map.at("YT_CORR") + @as(u32, @intCast(k)), v - 32768);
    for (2..257) |d| {
        const r: i32 = @intCast((1 << 23) / d + 1);
        try h.putY(&st, gpa, map.at("YT_RCP") + @as(u32, @intCast(2 * d)), r >> 12);
        try h.putY(&st, gpa, map.at("YT_RCP") + @as(u32, @intCast(2 * d + 1)), r & 0xFFF);
    }
    // icdf tables, one byte a word, up to their 0
    var tables: std.StringHashMapUnmanaged(u32) = .empty;
    defer tables.deinit(gpa);
    var ynext: u32 = map.at("YT_END");

    // the script: init, then the ops, in chunks
    var all: std.ArrayList(range.Op) = .empty;
    defer all.deinit(gpa);
    try all.append(gpa, .{ .kind = .init, .storage = @intCast(in.buf.len) });
    try all.appendSlice(gpa, in.ops.items);
    var at: usize = 0;
    while (at < all.items.len) {
        const n: usize = @min(max_ops, all.items.len - at);
        for (all.items[at .. at + n], 0..) |op, i| {
            var a = op.a;
            var b = op.b;
            switch (op.kind) {
                .icdf => {
                    const t = op.table.?;
                    const gop = try tables.getOrPut(gpa, t);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = ynext;
                        for (t) |v| {
                            try h.putY(&st, gpa, ynext, v);
                            ynext += 1;
                        }
                    }
                    b = op.a;
                    a = gop.value_ptr.* - 1;
                },
                .uint => {
                    a = (op.a - 1) >> 15;
                    b = (op.a - 1) & 0x7FFF;
                },
                .laplace => {},
                else => {},
            }
            const base: u32 = @intCast(5 * i);
            try h.putX(&st, gpa, base, @intCast(kindCode(op.kind)));
            try h.putX(&st, gpa, base + 1, sw(a));
            try h.putX(&st, gpa, base + 2, sw(b));
            try h.putX(&st, gpa, base + 3, sw(op.c));
            try h.putX(&st, gpa, base + 4, @intCast(op.storage));
        }
        try h.putX(&st, gpa, @intCast(5 * n), 0);
        _ = try h.emu.runFrom(gpa, &st, prog, 0, 1 << 26);
        try testing.expect(st.halted);
        for (all.items[at .. at + n], 0..) |op, i| {
            const o: u32 = outb + @as(u32, @intCast(6 * i));
            const got = [6]u32{ st.readX(o) orelse 0xDEAD, st.readX(o + 1) orelse 0xDEAD, st.readX(o + 2) orelse 0xDEAD, st.readX(o + 3) orelse 0xDEAD, st.readX(o + 4) orelse 0xDEAD, st.readX(o + 5) orelse 0xDEAD };
            const rng = (got[2] << 15) +% got[3];
            const val = (got[4] << 15) +% got[5];
            const ok_state = op.kind == .init or (rng == op.rng and val == op.val);
            const ok_ret = switch (op.kind) {
                .init, .update => true,
                .uint => ((got[0] << 15) | got[1]) == op.ret,
                else => got[0] == w24(op.ret),
            };
            if (!ok_state or !ok_ret) {
                std.debug.print("op {d} {s} a {d} b {d} c {d}: got ret {x} {x} rng {x} val {x}, want ret {x} rng {x} val {x}\n", .{ at + i, @tagName(op.kind), op.a, op.b, op.c, got[0], got[1], rng, val, op.ret, op.rng, op.val });
                return error.Mismatch;
            }
        }
        // the next chunk runs on the decoder's state in X
        at += n;
    }
    return all.items.len;
}

test "opus_rd replays the oracle's range decoding of real packets" {
    const gpa = testing.allocator;
    const prog = try h.assemble(gpa, driver);
    defer gpa.free(prog);

    var col: Collector = .{ .gpa = gpa };
    defer col.deinit();
    range.tracer = .{ .ctx = &col, .f = Collector.f };
    defer range.tracer = null;

    const pkts = try pk.split(gpa, @embedFile("modes.pkts"));
    defer gpa.free(pkts);
    var dec = opus.decoder.Decoder.init(1);
    var pcm: [opus.decoder.max_frame * 2]i16 = undefined;
    for (pkts) |p| _ = try dec.decode(p, &pcm);
    range.tracer = null;
    try testing.expect(!col.failed);

    // every kind, and ec_dec_uint's three paths (one symbol; raw bits up to 15; more)
    var kinds: [std.enums.values(range.OpKind).len]usize = @splat(0);
    var uints: [3]usize = @splat(0);
    for (col.list.items) |in| for (in.ops.items) |op| {
        kinds[@backingInt(op.kind)] += 1;
        if (op.kind == .uint) {
            const ftb = range.ilog(op.a - 1);
            uints[if (ftb <= 8) 0 else if (ftb <= 23) 1 else 2] += 1;
        }
    };
    for (kinds, 0..) |n, k| switch (@as(range.OpKind, @fromBackingInt(@intCast(k)))) {
        .init, .icdf16, .decode_bin => {}, // decode_bin: inside laplace
        else => |kind| if (n == 0) {
            std.debug.print("no {s}\n", .{@tagName(kind)});
            return error.Coverage;
        },
    };
    for (uints) |n| try testing.expect(n > 0);
    var ops: usize = 0;
    for (col.list.items) |*in| ops += try replay(gpa, prog, in);
    try testing.expect(ops > 10000);
}
