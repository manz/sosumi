//! Sizes and speeds the tests measure on the way. A passing run prints nothing: Zig's build shows
//! any run that writes to stderr under "failed command". `zig build test -Dstats` prints them.
const std = @import("std");

pub fn report(comptime fmt: []const u8, args: anytype) void {
    if (@import("root").stats) std.debug.print(fmt, args);
}
