# sosumi

Docs: https://chikuma.ringum.net/architecture/sm1/

Audio decoders for the iPod Classic 6G's sm1 DSP, written in x17 assembly and loaded by
the host firmware.

The firmware image carries its own sm1 codec programs. The decoders here are written from the
public specs and permissively licensed decoders (`NOTICE`), not from those programs, and checked
against what the device measurably does. Claude read those programs to help build x17, in separate
sessions. What was passed over is how the chip works, how a program exchanges data with the CPU,
test results and timings. Some of Apple's AAC program is also visible in x17's public source, which
sosumi sessions partly read. The first AAC and ALAC stages were written in an x17 session and
audited before they moved here (`docs/x17-import.md`). `docs/cleanroom.md` has the rules and where
the line is blurry.

## Status

AAC-LC, MP3 (MPEG-1/2/2.5 Layer III), ALAC and mono Opus (CELT, SILK and hybrid) decode on sm1
and play on the device in real time; the Opus image is bit-exact on the device. Opus takes
single-frame packets of up to 20 ms, the shape of podcast streams; multi-frame packets are open.
A second image, `opus_music`, decodes stereo CELT, what libopus makes of music at 64 kbps and up. It
is bit-exact on the device and real time at sm1's faster clocks, but not yet timed on battery
(`specs/opus.md`). Each sm1 program is bit-exact against its Zig twin in `ref/dsp`, and the twins stay within one or
two LSB of ffmpeg and afconvert on the test fixtures.

| codec | sm1 mode | real-time budget at 48 kHz          |
|-------|----------|-------------------------------------|
| AAC   | 0        | ~621K bundles per 1024-sample frame |
| MP3   | 1        | ~642K bundles per 1152-sample frame |
| ALAC  | 3        | ~2.28M bundles per 4096-sample packet |
| Opus  | 7        | ~535K bundles per 960-sample frame  |

`dspplay --profile=N` prints a stream's worst case against these. Opus's worst hybrid packet is
over its base-clock budget and under the 1.07M ceiling of a 20 ms frame (`specs/opus.md`). Opus runs in
mode 3's memory map.

## Layout

    ref/         the reference models in Zig: ref/{aac,mp3,alac,opus} at sm1's widths, and
                 ref/dsp the twins the sm1 programs match word for word
    dsp/         the sm1 programs: dsp/lib/*.sm (x17 assembly), the host-model players and
                 their tests, the image sources
    docs/        reading list, clean-room rules, x17 import notes
    third_party/ vendored permissive sources (Apache 2.0, CC0, public domain), see NOTICE
    tools/       sm1image builds the .x17i images; dspplay runs a stream through the sm1
                 program in x17's emulator (--check, --profile=N); compare/ checks the models
                 against ffmpeg and afconvert PCM (tools/compare/gen.sh, then
                 zig-out/bin/compare in.aac|in.mp3 ref.s16); alacdec/ decodes an .m4a to raw
                 PCM for a byte-exact cmp (tools/alacdec/gen.sh); opusdec/ decodes Opus
                 packets with the reference model and builds the Opus fixtures
    specs/       one spec per codec: target scope, what the device is known to do, what is open
      aac.md
      mp3.md
      alac.md
      opus.md
      ac3.md     not started
      dsp.md     the port to sm1

## Build

    zig build test    reference models, twins, and the sm1 programs in x17's emulator;
                      silent when they pass, -Dstats prints the sizes and speeds measured
    zig build sm1     zig-out/sm1/{aac,mp3,alac,opus,opus_music}.x17i, each with a .json source map

The tests need no iPod. The packets they read are tracked in `testdata/`; the audio and PCM those
came from are not (`tools/compare/gen.sh`, `tools/alacdec/gen.sh`, `tools/opusdec/gen.sh` and
`fixtures.sh` generate them).

Related repositories:

    x17       the sm1 assembler and emulator, with the silicon-gated ISA (pinned in build.zig.zon)
    Chikuma   the iPod Classic firmware that loads these images: https://chikuma.ringum.net/
              (sm1: https://chikuma.ringum.net/architecture/sm1/)

Addresses in the specs are sm1 X/Y word addresses.

Licensed under Apache 2.0 (`LICENSE`). sosumi is a clean-room implementation; `docs/cleanroom.md` sets
out which sources it may use.
