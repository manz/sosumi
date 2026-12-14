//! The packet files `opusdec --dump` writes: per packet a little-endian u32 length, then the
//! packet behind its two-byte big-endian length (specs/opus.md, "sm1 program").
const std = @import("std");

/// The packets' payloads, without either length (caller frees the list).
pub fn split(gpa: std.mem.Allocator, bytes: []const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    var at: usize = 0;
    while (at + 4 <= bytes.len) {
        const n = std.mem.readInt(u32, bytes[at..][0..4], .little);
        at += 4;
        if (n < 2 or n > bytes.len - at) return error.BadPacketFile;
        try list.append(gpa, bytes[at + 2 .. at + n]);
        at += n;
    }
    return list.toOwnedSlice(gpa);
}
