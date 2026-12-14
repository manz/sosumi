//! The RFC 6716 / RFC 8251 conformance metric, ported from libopus src/opus_compare.c
//! (third_party/libopus/opus_compare.c, BSD-3): a pseudo noise-to-mask ratio over 21 bands of
//! a 480-point windowed DFT, stepped by 120 samples.
//!
//!     opuscompare [-s] [-r rate] reference.s16 decoded.s16
//!
//! The reference is always stereo 48 kHz (a .dec file); without -s it is downmixed and the
//! decoded file is mono. Exit 0 when the vector passes. A test tool: floating point is fine
//! here, it is not the decoder.
const std = @import("std");

const nbands = 21;
const nfreqs = 240;
const bands = [nbands + 1]usize{ 0, 2, 4, 6, 8, 10, 12, 14, 16, 20, 24, 28, 32, 40, 48, 56, 68, 80, 96, 120, 156, 200 };
const win_size = 480;
const win_step = 120;
const pi: f32 = 3.14159265;

fn readPcm(gpa: std.mem.Allocator, data: []const u8, channels: usize) ![]f32 {
    const n = data.len / (2 * channels);
    const out = try gpa.alloc(f32, n * channels);
    for (out, 0..) |*s, i| s.* = @floatFromInt(std.mem.readInt(i16, data[2 * i ..][0..2], .little));
    return out;
}

fn bandEnergy(out: ?[]f32, ps: []f32, nb: usize, in: []const f32, nch: usize, nframes: usize, wsz: usize, step: usize, downsample: usize, gpa: std.mem.Allocator) !void {
    const window = try gpa.alloc(f32, (3 + nch) * wsz);
    defer gpa.free(window);
    const c = window[wsz .. 2 * wsz];
    const s = window[2 * wsz .. 3 * wsz];
    const x = window[3 * wsz ..];
    const ps_sz = wsz / 2;
    const wf: f32 = @floatFromInt(wsz);
    for (0..wsz) |j| {
        const jf: f32 = @floatFromInt(j);
        window[j] = 0.5 - 0.5 * @as(f32, @floatCast(@cos(@as(f64, (2 * pi / (wf - 1)) * jf))));
        c[j] = @floatCast(@cos(@as(f64, (2 * pi / wf) * jf)));
        s[j] = @floatCast(@sin(@as(f64, (2 * pi / wf) * jf)));
    }
    const dsf: f32 = @floatFromInt(downsample);
    for (0..nframes) |xi| {
        for (0..nch) |ci| for (0..wsz) |k| {
            x[ci * wsz + k] = window[k] * in[(xi * step + k) * nch + ci];
        };
        var xj: usize = 0;
        for (0..nb) |bi| {
            var p = [2]f32{ 0, 0 };
            while (xj < bands[bi + 1]) : (xj += 1) {
                for (0..nch) |ci| {
                    var re: f32 = 0;
                    var im: f32 = 0;
                    var ti: usize = 0;
                    for (0..wsz) |k| {
                        re += c[ti] * x[ci * wsz + k];
                        im -= s[ti] * x[ci * wsz + k];
                        ti += xj;
                        if (ti >= wsz) ti -= wsz;
                    }
                    re *= dsf;
                    im *= dsf;
                    const v = re * re + im * im + 100000;
                    ps[(xi * ps_sz + xj) * nch + ci] = v;
                    p[ci] += v;
                }
            }
            if (out) |o| {
                const w: f32 = @floatFromInt(bands[bi + 1] - bands[bi]);
                o[(xi * nbands + bi) * nch] = p[0] / w;
                if (nch == 2) o[(xi * nbands + bi) * nch + 1] = p[1] / w;
            }
        }
    }
}

pub const Result = struct { q: f32, err: f64 };

/// The metric. `x`: the stereo 48 kHz reference samples; `y`: the decoded ones at `rate`
/// with `nch` channels.
pub fn compare(gpa: std.mem.Allocator, x_raw: []const u8, y_raw: []const u8, nch: usize, rate: u32) !Result {
    const downsample: usize = 48000 / rate;
    const ybands: usize = switch (rate) {
        8000 => 13,
        12000 => 15,
        16000 => 17,
        24000 => 19,
        else => nbands,
    };
    const yfreqs = nfreqs / downsample;
    const x = try readPcm(gpa, x_raw, 2);
    defer gpa.free(x);
    const xlength = x.len / 2;
    if (nch == 1) {
        for (0..xlength) |i| x[i] = 0.5 * (x[2 * i] + x[2 * i + 1]);
    }
    const y = try readPcm(gpa, y_raw, nch);
    defer gpa.free(y);
    const ylength = y.len / nch;
    if (xlength != ylength * downsample) {
        std.debug.print("Sample counts do not match ({d}!={d}).\n", .{ xlength, ylength * downsample });
        return error.LengthMismatch;
    }
    if (xlength < win_size) return error.TooShort;
    const nframes = (xlength - win_size + win_step) / win_step;
    const xb = try gpa.alloc(f32, nframes * nbands * nch);
    defer gpa.free(xb);
    const xx = try gpa.alloc(f32, nframes * nfreqs * nch);
    defer gpa.free(xx);
    const yy = try gpa.alloc(f32, nframes * yfreqs * nch);
    defer gpa.free(yy);
    try bandEnergy(xb, xx, nbands, x, nch, nframes, win_size, win_step, 1, gpa);
    try bandEnergy(null, yy, ybands, y, nch, nframes, win_size / downsample, win_step / downsample, downsample, gpa);
    for (0..nframes) |xi| {
        for (1..nbands) |bi| for (0..nch) |ci| {
            xb[(xi * nbands + bi) * nch + ci] += 0.1 * xb[(xi * nbands + bi - 1) * nch + ci];
        };
        var bi: usize = nbands - 1;
        while (bi > 0) {
            bi -= 1;
            for (0..nch) |ci| xb[(xi * nbands + bi) * nch + ci] += 0.03 * xb[(xi * nbands + bi + 1) * nch + ci];
        }
        if (xi > 0) {
            for (0..nbands) |b| for (0..nch) |ci| {
                xb[(xi * nbands + b) * nch + ci] += 0.5 * xb[((xi - 1) * nbands + b) * nch + ci];
            };
        }
        if (nch == 2) {
            for (0..nbands) |b| {
                const l = xb[(xi * nbands + b) * nch + 0];
                const r = xb[(xi * nbands + b) * nch + 1];
                xb[(xi * nbands + b) * nch + 0] += 0.01 * r;
                xb[(xi * nbands + b) * nch + 1] += 0.01 * l;
            }
        }
        for (0..ybands) |b| for (bands[b]..bands[b + 1]) |xj| for (0..nch) |ci| {
            xx[(xi * nfreqs + xj) * nch + ci] += 0.1 * xb[(xi * nbands + b) * nch + ci];
            yy[(xi * yfreqs + xj) * nch + ci] += 0.1 * xb[(xi * nbands + b) * nch + ci];
        };
    }
    for (0..ybands) |b| for (bands[b]..bands[b + 1]) |xj| for (0..nch) |ci| {
        var xtmp = xx[xj * nch + ci];
        var ytmp = yy[xj * nch + ci];
        for (1..nframes) |xi| {
            const xtmp2 = xx[(xi * nfreqs + xj) * nch + ci];
            const ytmp2 = yy[(xi * yfreqs + xj) * nch + ci];
            xx[(xi * nfreqs + xj) * nch + ci] += xtmp;
            yy[(xi * yfreqs + xj) * nch + ci] += ytmp;
            xtmp = xtmp2;
            ytmp = ytmp2;
        }
    };
    const max_compare: usize = if (rate == 48000) bands[nbands] else if (rate == 12000) bands[ybands] else bands[ybands] - 3;
    var err: f64 = 0;
    for (0..nframes) |xi| {
        var ef: f64 = 0;
        for (0..ybands) |b| {
            var eb: f64 = 0;
            var xj = bands[b];
            while (xj < bands[b + 1] and xj < max_compare) : (xj += 1) {
                for (0..nch) |ci| {
                    const re: f32 = yy[(xi * yfreqs + xj) * nch + ci] / xx[(xi * nfreqs + xj) * nch + ci];
                    var im: f32 = @floatCast(@as(f64, re) - @log(@as(f64, re)) - 1);
                    if (xj >= 79 and xj <= 81) im *= 0.1;
                    if (xj == 80) im *= 0.1;
                    eb += im;
                }
            }
            eb /= @floatFromInt((bands[b + 1] - bands[b]) * nch);
            ef += eb * eb;
        }
        ef /= nbands;
        ef *= ef;
        err += ef * ef;
    }
    err = std.math.pow(f64, err / @as(f64, @floatFromInt(nframes)), 1.0 / 16.0);
    const q: f32 = @floatCast(100 * (1 - 0.5 * @log(1 + err) / @log(1.13)));
    return .{ .q = q, .err = err };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var nch: usize = 1;
    var rate: u32 = 48000;
    var i: usize = 1;
    if (i < args.len and std.mem.eql(u8, args[i], "-s")) {
        nch = 2;
        i += 1;
    }
    if (i + 1 < args.len and std.mem.eql(u8, args[i], "-r")) {
        rate = try std.fmt.parseInt(u32, args[i + 1], 10);
        i += 2;
    }
    if (args.len - i != 2) {
        std.debug.print("usage: opuscompare [-s] [-r rate2] <file1.sw> <file2.sw>\n", .{});
        std.process.exit(1);
    }
    const cwd = std.Io.Dir.cwd();
    const a = try cwd.readFileAlloc(io, args[i], gpa, .limited(1 << 31));
    defer gpa.free(a);
    const b = try cwd.readFileAlloc(io, args[i + 1], gpa, .limited(1 << 31));
    defer gpa.free(b);
    const r = compare(gpa, a, b, nch, rate) catch std.process.exit(1);
    if (r.q < 0) {
        std.debug.print("Test vector FAILS\nInternal weighted error is {d:.6}\n", .{r.err});
        std.process.exit(1);
    }
    std.debug.print("Test vector PASSES\nOpus quality metric: {d:.1} % (internal weighted error is {d:.6})\n", .{ r.q, r.err });
}
