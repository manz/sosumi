//! Opus (RFC 6716, updated by RFC 8251) and Ogg Opus (RFC 7845), after libopus's FIXED_POINT
//! decoder (github.com/xiph/opus v1.5.2, BSD-3; third_party/libopus), at sm1's widths.
pub const count = @import("count.zig");
pub const range = @import("range.zig");
pub const packet = @import("packet.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
