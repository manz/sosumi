//! The packet files `opusdec --dump` writes, in `x17 play -p`'s framing: per packet a
//! little-endian u32 length, then the packet. The host passes each packet's length at
//! Y:0xFD86 (specs/opus.md, "Host contract").
const std = @import("std");

/// The packets (caller frees the list).
pub fn split(gpa: std.mem.Allocator, bytes: []const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    var at: usize = 0;
    while (at + 4 <= bytes.len) {
        const n = std.mem.readInt(u32, bytes[at..][0..4], .little);
        at += 4;
        if (n > bytes.len - at) return error.BadPacketFile;
        try list.append(gpa, bytes[at .. at + n]);
        at += n;
    }
    return list.toOwnedSlice(gpa);
}
