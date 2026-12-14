//! Opus (RFC 6716, updated by RFC 8251), after libopus's FIXED_POINT
//! decoder (github.com/xiph/opus v1.5.2, BSD-3; third_party/libopus), at sm1's widths.
pub const count = @import("count.zig");
pub const range = @import("range.zig");
pub const packet = @import("packet.zig");
pub const fx = @import("fx.zig");
pub const mathops = @import("mathops.zig");
pub const celt = struct {
    pub const tables = @import("celt/tables.zig");
    pub const rate = @import("celt/rate.zig");
    pub const energy = @import("celt/energy.zig");
    pub const cwrs = @import("celt/cwrs.zig");
    pub const vq = @import("celt/vq.zig");
    pub const bands = @import("celt/bands.zig");
    pub const mdct = @import("celt/mdct.zig");
    pub const postfilter = @import("celt/postfilter.zig");
    pub const decoder = @import("celt/decoder.zig");
};
pub const silk = struct {
    pub const tables = @import("silk/tables.zig");
    pub const wide = @import("silk/wide.zig");
    pub const params = @import("silk/params.zig");
    pub const core = @import("silk/core.zig");
    pub const decoder = @import("silk/decoder.zig");
};
pub const resampler = @import("resampler.zig");
pub const decoder = @import("decoder.zig");

test {
    @import("std").testing.refAllDecls(@This());
    @import("std").testing.refAllDecls(celt);
    @import("std").testing.refAllDecls(silk);
}
