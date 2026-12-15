//! The range decoder of RFC 6716 §4.1, after libopus celt/entdec.c and celt/laplace.c.
//!
//! rng and val are 32-bit (a two-word quantity on sm1: every op on them is a word pair). The
//! two divisions of ec_decode (rng / ft, then val / (rng / ft)) are restoring divisions, one
//! compare-and-subtract per quotient bit; sm1 has no divider. Everything else is shifts,
//! 32 x 16 products (ec_dec_icdf, ec_dec_update) and compares. Raw bits are read from the end
//! of the frame (§4.1.4).
const std = @import("std");
const count = @import("count.zig");

const sym_bits = 8;
const code_bits = 32;
const code_top: u32 = 1 << (code_bits - 1);
const code_bot: u32 = code_top >> sym_bits;
const code_extra = (code_bits - 2) % sym_bits + 1;
const sym_max: u32 = (1 << sym_bits) - 1;
const uint_bits = 8;
pub const bitres = 3;

/// Diagnostics, like count.zig: when set, every top-level symbol operation is reported with its
/// arguments and result (ref/dsp/opus's range-decoder test replays them on sm1). Operations
/// made inside another (uint's decode, laplace's decodeBin) are not reported on their own.
/// `buf` names the decoder (a redundant frame's runs between its host frame's operations);
/// storage, rng and val are the decoder's after the operation.
pub const OpKind = enum(u8) { init, logp, icdf, icdf16, decode, decode_bin, update, bits, uint, laplace, tell, tell_frac };
pub const Op = struct { kind: OpKind, a: u32 = 0, b: u32 = 0, c: u32 = 0, ret: u32 = 0, table: ?[]const u8 = null, table16: ?[]const u16 = null, buf: []const u8 = &.{}, storage: u32 = 0, rng: u32 = 0, val: u32 = 0 };
pub const Tracer = struct { ctx: *anyopaque, f: *const fn (*anyopaque, Op) void };
pub var tracer: ?Tracer = null;
var depth: u32 = 0;

fn report(self: *const Decoder, op: Op) void {
    var o = op;
    o.buf = self.buf;
    o.storage = self.storage;
    o.rng = self.rng;
    o.val = self.val;
    if (tracer) |t| if (depth == 0) t.f(t.ctx, o);
}

/// floor(log2(x)) + 1, 0 for 0 (EC_ILOG).
pub fn ilog(x: u32) u32 {
    return 32 - @as(u32, @clz(x));
}

/// n / d by restoring division: one compare and subtract per quotient bit.
pub fn udiv(n: u32, d: u32) u32 {
    std.debug.assert(d != 0);
    count.c.div += 1;
    if (n < d) return 0;
    const steps: u5 = @intCast(ilog(n) - ilog(d));
    var r: u32 = n;
    // d << steps < 2^ilog(n): fits 32 bits
    const dd: u32 = d << steps;
    var q: u32 = 0;
    var k: u6 = steps;
    var sh = dd;
    while (true) : (k -= 1) {
        count.c.div_steps += 1;
        q <<= 1;
        if (r >= sh) {
            r -= sh;
            q |= 1;
        }
        if (k == 0) break;
        sh >>= 1;
    }
    return q;
}

pub const Decoder = struct {
    buf: []const u8,
    /// Bytes in the frame; hybrid frames shrink it by the redundant CELT frame's.
    storage: u32,
    offs: u32 = 0,
    end_offs: u32 = 0,
    end_window: u32 = 0,
    nend_bits: u32 = 0,
    nbits_total: i32,
    rng: u32,
    val: u32 = 0,
    ext: u32 = 0,
    rem: u32 = 0,
    err: bool = false,

    pub fn init(buf: []const u8) Decoder {
        var d: Decoder = .{
            .buf = buf,
            .storage = @intCast(buf.len),
            .nbits_total = code_bits + 1 - ((code_bits - code_extra) / sym_bits) * sym_bits,
            .rng = 1 << code_extra,
        };
        d.rem = d.readByte();
        d.val = d.rng - 1 - (d.rem >> (sym_bits - code_extra));
        d.normalize();
        report(&d, .{ .kind = .init });
        return d;
    }

    fn readByte(self: *Decoder) u32 {
        if (self.offs < self.storage) {
            self.offs += 1;
            return self.buf[self.offs - 1];
        }
        return 0;
    }

    fn readByteFromEnd(self: *Decoder) u32 {
        if (self.end_offs < self.storage) {
            self.end_offs += 1;
            return self.buf[self.storage - self.end_offs];
        }
        return 0;
    }

    fn normalize(self: *Decoder) void {
        while (self.rng <= code_bot) {
            self.nbits_total += sym_bits;
            self.rng <<= sym_bits;
            var sym = self.rem;
            self.rem = self.readByte();
            sym = ((sym << sym_bits) | self.rem) >> (sym_bits - code_extra);
            self.val = ((self.val << sym_bits) +% (sym_max & ~sym)) & (code_top - 1);
        }
    }

    /// The cumulative frequency of the next symbol, out of ft (§4.1.2).
    pub fn decode(self: *Decoder, ft: u32) u32 {
        self.ext = udiv(self.rng, ft);
        const s = udiv(self.val, self.ext);
        const r = ft - @min(s + 1, ft);
        report(self, .{ .kind = .decode, .a = ft, .ret = r });
        return r;
    }

    /// decode() for ft = 2^bits: a shift, no division of rng.
    pub fn decodeBin(self: *Decoder, nbits: u5) u32 {
        self.ext = self.rng >> nbits;
        const s = udiv(self.val, self.ext);
        const ft = @as(u32, 1) << nbits;
        const r = ft - @min(s + 1, ft);
        report(self, .{ .kind = .decode_bin, .a = nbits, .ret = r });
        return r;
    }

    pub fn update(self: *Decoder, fl: u32, fh: u32, ft: u32) void {
        count.c.sym += 1;
        const s = self.ext *% (ft - fh);
        self.val -%= s;
        self.rng = if (fl > 0) self.ext *% (fh - fl) else self.rng -% s;
        self.normalize();
        report(self, .{ .kind = .update, .a = fl, .b = fh, .c = ft });
    }

    /// One bit whose probability of a one is 1 / 2^logp.
    pub fn bitLogp(self: *Decoder, logp: u5) bool {
        count.c.sym += 1;
        const r = self.rng;
        const d = self.val;
        const s = r >> logp;
        const ret = d < s;
        if (!ret) self.val = d - s;
        self.rng = if (ret) s else r - s;
        self.normalize();
        report(self, .{ .kind = .logp, .a = logp, .ret = @intFromBool(ret) });
        return ret;
    }

    /// A symbol from an inverse CDF table of 8-bit entries over 2^ftb (§4.1.3.3).
    pub fn icdf(self: *Decoder, table: []const u8, ftb: u5) u32 {
        const r = self.icdfAny(u8, table, ftb);
        report(self, .{ .kind = .icdf, .a = ftb, .ret = r, .table = table });
        return r;
    }

    pub fn icdf16(self: *Decoder, table: []const u16, ftb: u5) u32 {
        const r = self.icdfAny(u16, table, ftb);
        report(self, .{ .kind = .icdf16, .a = ftb, .ret = r, .table16 = table });
        return r;
    }

    fn icdfAny(self: *Decoder, comptime T: type, table: []const T, ftb: u5) u32 {
        count.c.sym += 1;
        var s = self.rng;
        const d = self.val;
        const r = s >> ftb;
        var ret: u32 = 0;
        var t: u32 = undefined;
        while (true) : (ret += 1) {
            t = s;
            count.c.lut += 1;
            s = r *% table[ret];
            if (d >= s) break;
        }
        self.val = d - s;
        self.rng = t - s;
        self.normalize();
        return ret;
    }

    /// A uniform integer in [0, ft) (§4.1.5).
    pub fn uint(self: *Decoder, ft_in: u32) u32 {
        depth += 1;
        const r = self.uintInner(ft_in);
        depth -= 1;
        report(self, .{ .kind = .uint, .a = ft_in, .ret = r });
        return r;
    }

    fn uintInner(self: *Decoder, ft_in: u32) u32 {
        std.debug.assert(ft_in > 1);
        const ft1 = ft_in - 1;
        var ftb = ilog(ft1);
        if (ftb > uint_bits) {
            ftb -= uint_bits;
            const ft = (ft1 >> @intCast(ftb)) + 1;
            const s = self.decode(ft);
            self.update(s, s + 1, ft);
            const t = (s << @intCast(ftb)) | self.bits(@intCast(ftb));
            if (t <= ft1) return t;
            self.err = true;
            return ft1;
        }
        const s = self.decode(ft_in);
        self.update(s, s + 1, ft_in);
        return s;
    }

    /// Raw bits from the end of the frame (§4.1.4).
    pub fn bits(self: *Decoder, n: u5) u32 {
        count.c.sym += 1;
        var window = self.end_window;
        var available = self.nend_bits;
        if (available < n) {
            while (true) {
                window |= self.readByteFromEnd() << @intCast(available);
                available += sym_bits;
                if (available > 32 - sym_bits) break;
            }
        }
        const ret = window & ((@as(u32, 1) << n) - 1);
        window = if (n == 0) window else window >> n;
        available -= n;
        self.end_window = window;
        self.nend_bits = available;
        self.nbits_total += n;
        report(self, .{ .kind = .bits, .a = n, .ret = ret });
        return ret;
    }

    /// Whole bits used so far, rounded up (§4.1.6.1).
    pub fn tell(self: *const Decoder) i32 {
        const r = self.nbits_total - @as(i32, @intCast(ilog(self.rng)));
        report(self, .{ .kind = .tell, .ret = @bitCast(r) });
        return r;
    }

    /// Bits used in 1/8 bit units (§4.1.6.2), the table form of ec_tell_frac.
    pub fn tellFrac(self: *const Decoder) u32 {
        const correction = [8]u32{ 35733, 38967, 42495, 46340, 50535, 55109, 60097, 65535 };
        const nbits: u32 = @as(u32, @intCast(self.nbits_total)) << bitres;
        var l = ilog(self.rng);
        const r = self.rng >> @intCast(l - 16);
        var b = (r >> 12) - 8;
        b += @intFromBool(r > correction[b]);
        l = (l << 3) + b;
        report(self, .{ .kind = .tell_frac, .ret = nbits -% l });
        return nbits -% l;
    }

    /// A Laplace-distributed energy delta (ec_laplace_decode, §4.3.2.1).
    pub fn laplace(self: *Decoder, fs_in: u32, decay: u32) i32 {
        depth += 1;
        const r = self.laplaceInner(fs_in, decay);
        depth -= 1;
        report(self, .{ .kind = .laplace, .a = fs_in, .b = decay, .ret = @bitCast(r) });
        return r;
    }

    fn laplaceInner(self: *Decoder, fs_in: u32, decay: u32) i32 {
        const minp = 1;
        const nmin = 16;
        var fs = fs_in;
        var val: i32 = 0;
        const fm = self.decodeBin(15);
        var fl: u32 = 0;
        if (fm >= fs) {
            val += 1;
            fl = fs;
            fs = (((32768 - minp * (2 * nmin) - fs) * (16384 - decay)) >> 15) + minp;
            while (fs > minp and fm >= fl + 2 * fs) {
                fs *= 2;
                fl += fs;
                fs = (((fs - 2 * minp) * decay) >> 15) + minp;
                val += 1;
            }
            if (fs <= minp) {
                const di = (fm - fl) >> 1;
                val += @intCast(di);
                fl += 2 * di * minp;
            }
            if (fm < fl + fs) val = -val else fl += fs;
        }
        self.update(fl, @min(fl + fs, 32768), 32768);
        return val;
    }
};

const testing = std.testing;

test "udiv matches the quotient" {
    const cases = [_][2]u32{ .{ 0xFFFFFFFF, 1 }, .{ 0x80000000, 3 }, .{ 12345, 12346 }, .{ 1 << 31, 256 }, .{ 99, 7 } };
    for (cases) |c| try testing.expectEqual(c[0] / c[1], udiv(c[0], c[1]));
}

test "an all-zero frame decodes as the encoder's zero state" {
    // RFC 6716 §4.1.1: rng starts at 128 after init and normalisation brings it above 2^23.
    var d = Decoder.init(&@as([8]u8, @splat(0)));
    try testing.expect(d.rng > code_bot);
    try testing.expectEqual(@as(i32, 1), d.tell());
    try testing.expectEqual(@as(u32, 8), d.tellFrac());
    // val = rng - 1 sits at the top of the range: the first symbol of each distribution
    try testing.expectEqual(@as(u32, 0), d.icdf(&.{ 200, 100, 0 }, 8));
    try testing.expect(!d.bitLogp(1));
}

test "raw bits come from the end of the frame, LSB first" {
    var d = Decoder.init(&.{ 0, 0, 0, 0b1010_0110 });
    try testing.expectEqual(@as(u32, 0b110), d.bits(3));
    try testing.expectEqual(@as(u32, 0b10100), d.bits(5));
}

test "uint splits wide ranges into a coded top and raw low bits" {
    var d = Decoder.init(&@as([8]u8, @splat(0xFF)));
    const v = d.uint(1 << 20);
    try testing.expect(v < 1 << 20);
    try testing.expect(!d.err);
}
