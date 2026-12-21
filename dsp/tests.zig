//! The sm1 stage libraries in dsp/lib, each tested in x17's emulator against its ref/dsp twin.
test {
    _ = @import("map.zig");
    _ = @import("test/bits.zig");
    _ = @import("test/ybits.zig");
    _ = @import("test/pcm.zig");
    _ = @import("test/huffman.zig");
    _ = @import("test/sections.zig");
    _ = @import("test/dequant.zig");
    _ = @import("test/stereo.zig");
    _ = @import("test/pns.zig");
    _ = @import("test/tns.zig");
    _ = @import("test/imdct.zig");
    _ = @import("test/window.zig");
    _ = @import("test/aac.zig");
    _ = @import("test/alac.zig");
    _ = @import("test/mp3.zig");
    _ = @import("test/mp3_player.zig");
    _ = @import("test/play.zig");
    _ = @import("mp3/tables.zig");
    _ = @import("test/size.zig");
    _ = @import("test/opus_rd.zig");
    _ = @import("test/opus.zig");
    _ = @import("test/opus_celt.zig");
    _ = @import("test/opus_music.zig");
    _ = @import("test/opus_stereo.zig");
    _ = @import("test/opus_twin.zig");
    _ = @import("test/opus_side.zig");
    _ = @import("test/opus_alloc.zig");
    _ = @import("test/opus_fine.zig");
    _ = @import("test/opus_pvq.zig");
    _ = @import("test/opus_vq.zig");
    _ = @import("test/opus_bands.zig");
    _ = @import("test/opus_syn.zig");
    _ = @import("test/silk_twin.zig");
    _ = @import("test/silk_arith.zig");
    _ = @import("test/silk_sm1.zig");
}
