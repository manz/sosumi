//! A test runner that runs one shard of the tests: `--shard=K/N` runs the tests whose index is K
//! mod N, so the build can run N shards of one compiled binary side by side. A passing shard prints
//! nothing unless `--stats` asks for its counts and the tests' own numbers (dsp/test/stats.zig).
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

/// Set by `--stats`, read by dsp/test/stats.zig.
pub var stats = false;

var args_buffer: [4096]u8 = undefined;

pub fn main(init: std.process.Init.Minimal) void {
    var fba: std.heap.FixedBufferAllocator = .init(&args_buffer);
    const args = init.args.toSlice(fba.allocator()) catch @panic("unable to read the arguments");
    var shard: usize = 0;
    var shards: usize = 1;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--stats")) stats = true;
        if (!std.mem.startsWith(u8, arg, "--shard=")) continue;
        const spec = arg["--shard=".len..];
        const slash = std.mem.indexOfScalar(u8, spec, '/') orelse @panic("--shard=K/N");
        shard = std.fmt.parseUnsigned(usize, spec[0..slash], 10) catch @panic("--shard=K/N");
        shards = std.fmt.parseUnsigned(usize, spec[slash + 1 ..], 10) catch @panic("--shard=K/N");
    }

    var ok: usize = 0;
    var failed: usize = 0;
    var skipped: usize = 0;
    var leaks: usize = 0;
    for (builtin.test_functions, 0..) |t, i| {
        if (i % shards != shard) continue;
        testing.allocator_instance = .init(std.heap.page_allocator, .{});
        testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
        testing.environ = init.environ;
        defer {
            testing.io_instance.deinit();
            if (testing.allocator_instance.deinit() != 0) {
                leaks += 1;
                std.debug.print("LEAK {s}\n", .{t.name});
            }
        }
        if (t.func()) |_| {
            ok += 1;
        } else |err| switch (err) {
            error.SkipZigTest => skipped += 1,
            else => {
                failed += 1;
                std.debug.print("FAIL ({t}) {s}\n", .{ err, t.name });
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            },
        }
    }
    const bad = failed != 0 or leaks != 0;
    if (bad or stats) std.debug.print("shard {d}/{d}: {d} passed, {d} skipped, {d} failed\n", .{ shard, shards, ok, skipped, failed });
    if (bad) std.process.exit(1);
}
