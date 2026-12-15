//! SILK's decoder resampler from 8, 12 or 16 kHz to 48 kHz, after libopus silk/resampler.c,
//! resampler_private_IIR_FIR.c and resampler_private_up2_HQ.c: 2x up-sampling by two
//! three-stage all-pass chains, then an 8-tap FIR interpolator at 1/12-sample phases.
//!
//! Bit-exact with libopus. The all-pass states are libopus's int16 << 10 (27 bits), two
//! words each; each section's silk_SMULWB is two 16 x 16 partial products. The FIR is
//! int16 x int16. Buffers: 6 two-word states, 8 FIR samples, a 16-sample delay line, and a
//! 328-sample batch.
const std = @import("std");
const fx = @import("fx.zig");
const t = @import("silk/tables.zig");
const wide = @import("silk/wide.zig");

const Word = fx.Word;
const Acc = fx.Acc;
const fir_order = 8;
const max_batch = 160;

pub const Resampler = struct {
    fs_in_khz: u8,
    input_delay: u8,
    inv_ratio_q16: i32,
    s_iir: [6]i32 = @splat(0),
    s_fir: [fir_order]i16 = @splat(0),
    delay_buf: [16]i16 = @splat(0),

    /// silk_resampler_init for the decoder, out at 48 kHz.
    pub fn init(fs_in_hz: u32) Resampler {
        const khz: u8 = @intCast(fs_in_hz / 1000);
        return .{
            .fs_in_khz = khz,
            .input_delay = switch (khz) {
                8 => 0,
                12 => 4,
                else => 7,
            },
            .inv_ratio_q16 = switch (khz) {
                8 => comptime invRatio(8000),
                12 => comptime invRatio(12000),
                else => comptime invRatio(16000),
            },
        };
    }

    /// ((fs_in << 15) / 48000) << 2, then raised until it covers the ratio (a constant).
    fn invRatio(comptime fs_in: i64) i32 {
        comptime var r: i64 = @divTrunc(fs_in << 15, 48000) << 2;
        inline while ((r * 48000) >> 16 < fs_in << 1) r += 1;
        return @intCast(r);
    }

    fn up2(self: *Resampler, out: []i16, in: []const i16) void {
        const s = &self.s_iir;
        for (in, 0..) |x, k| {
            const in32: i32 = @as(i32, x) << 10;
            out[2 * k] = chain(s[0..3], in32, t.up2_hq_0);
            out[2 * k + 1] = chain(s[3..6], in32, t.up2_hq_1);
        }
    }

    fn chain(s: *[3]i32, in32: i32, c: [3]i16) i16 {
        var y = in32 - s[0];
        var x = wide.smulwb(y, c[0]);
        const o1 = s[0] + x;
        s[0] = in32 + x;
        y = o1 - s[1];
        x = wide.smulwb(y, c[1]);
        const o2 = s[1] + x;
        s[1] = o1 + x;
        y = o2 - s[2];
        x = wide.smlawb(y, y, c[2]);
        const o3 = s[2] + x;
        s[2] = o2 + x;
        return wide.sat16(wide.rshiftRound(o3, 10));
    }

    /// silk_resampler_private_IIR_FIR; returns the samples written.
    fn iirFir(self: *Resampler, out: []i16, in_all: []const i16) usize {
        var buf: [2 * max_batch + fir_order]i16 = undefined;
        @memcpy(buf[0..fir_order], &self.s_fir);
        var in = in_all;
        var n_out: usize = 0;
        const batch: usize = @as(usize, self.fs_in_khz) * 10;
        var n: usize = 0;
        while (true) {
            n = @min(in.len, batch);
            self.up2(buf[fir_order..][0 .. 2 * n], in[0..n]);
            const max_index: i32 = @intCast(n << 17);
            var index: i32 = 0;
            while (index < max_index) : (index += self.inv_ratio_q16) {
                const ti: usize = @intCast(((index & 0xffff) * 12) >> 16);
                const b = buf[@intCast(index >> 16)..];
                const c = &t.frac_fir_12;
                var acc: Acc = 0;
                for (0..4) |j| acc += fx.mul(b[j], c[4 * ti + j]);
                for (0..4) |j| acc += fx.mul(b[7 - j], c[4 * (11 - ti) + j]);
                out[n_out] = fx.sat16(fx.pshr(acc, 15));
                n_out += 1;
            }
            in = in[n..];
            if (in.len == 0) break;
            std.mem.copyForwards(i16, buf[0..fir_order], buf[2 * n ..][0..fir_order]);
        }
        @memcpy(&self.s_fir, buf[2 * n ..][0..fir_order]);
        return n_out;
    }

    /// silk_resampler: `in` holds at least 1 ms; `out` gets in.len * 48 / fs_in_khz samples.
    pub fn run(self: *Resampler, out: []i16, in: []const i16) usize {
        const fs: usize = self.fs_in_khz;
        const d: usize = self.input_delay;
        const ns = fs - d;
        @memcpy(self.delay_buf[d..fs], in[0..ns]);
        var n = self.iirFir(out, self.delay_buf[0..fs]);
        n += self.iirFir(out[n..], in[ns .. in.len - d]);
        @memcpy(self.delay_buf[0..d], in[in.len - d ..]);
        return n;
    }
};

test "the resampler makes six times the samples and passes DC" {
    var r = Resampler.init(8000);
    var in: [160]i16 = @splat(1000);
    var out: [960]i16 = undefined;
    for (0..4) |_| try std.testing.expectEqual(@as(usize, 960), r.run(&out, &in));
    try std.testing.expect(@abs(@as(i32, out[900]) - 1000) < 20);
}
