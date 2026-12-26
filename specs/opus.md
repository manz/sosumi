# Opus decoder

Status: reference model working. `ref/opus/` decodes every RFC 8251 test vector with every
packet's final range matching the encoder's, and passes `opus_compare` on all 12 vectors in
mono and stereo. It is written at sm1's widths (24-bit words, 48-bit accumulator), with no
floating point and no 64-bit value in the decode path. On sm1 the packet path and the range
decoder run ("sm1 program"). Whether the
device can take 48 kHz output is `specs/questions.md` Q39.

## Goal and boundary

Decode Opus packets (RFC 6716, as updated by RFC 8251) to 16-bit PCM at 48 kHz, mono or
stereo, with arithmetic sm1 can run. The target use is 24 kbps mono podcasts, which are mostly
hybrid (SILK + CELT) frames with some CELT-only frames.

- In scope: SILK, hybrid and CELT modes; NB to FB bandwidths; frames of 2.5 to 60 ms; packet
  codes 0 to 3 (multi-frame packets of up to 120 ms); mono and stereo streams, each decodable
  to either output layout; the redundant CELT frames and cross-fades of mode switches (§4.5);
  the output gain.
- Out of scope: packet loss concealment, FEC (LBRR) decoding and DTX comfort noise. A lost or
  unreadable packet is silence of its duration. LBRR data is parsed (it shares the range coder)
  and dropped.
- Container: Opus in MP4 (Xiph's "Encapsulation of Opus in ISO Base Media File Format"),
  channel mapping family 0 only. `ref/mp4.zig` reads the `Opus` sample entry and its `dOps` box.
  Trimming follows that spec: the first non-empty edit's `media_time` is the samples dropped at
  the start (the encoder's pre-skip), its `segment_duration` the samples kept. Without an edit
  list, `PreSkip` is dropped and the end is the sum of the `stts` durations.
- The output is what libopus's FIXED_POINT decoder produces, to within the narrowing described
  under "Widths". Where libopus's float build differs from its fixed build (soft clipping, see
  "Validation"), this model follows the fixed build.

## Evidence labels

- **RFC**: RFC 6716 and RFC 8251, the normative decoder description and test vectors.
- **LIBOPUS**: libopus v1.5.2's FIXED_POINT decoder (BSD-3, `third_party/libopus`), RFC 6716's
  reference implementation, the model followed stage by stage.
- **ISOBMFF**: Xiph's Opus in ISO Base Media File Format.
- **FFMPEG**: PCM from the `ffmpeg` binary (libopus float); a reference output only.
- **MEASURED**, **OPEN**.

## Files and sources

| File | Stage | RFC 6716 | libopus |
|---|---|---|---|
| `ref/opus/range.zig` | range decoder, raw bits, Laplace | §4.1, §4.3.2.1 | celt/entdec.c, laplace.c |
| `ref/opus/packet.zig` | TOC, frame packing (codes 0-3) | §3 | src/opus.c |
| `ref/opus/fx.zig`, `mathops.zig` | fixed-point vocabulary, rcp, rsqrt, exp2, log2 | - | celt/fixed_generic.h, mathops.c, silk/SigProc_FIX.h |
| `ref/opus/celt/energy.zig` | coarse, fine, final energy | §4.3.2 | celt/quant_bands.c |
| `ref/opus/celt/rate.zig` | bit allocation | §4.3.3 | celt/rate.c |
| `ref/opus/celt/bands.zig`, `vq.zig`, `cwrs.zig` | shapes: PVQ, split, stereo, TF, folding, anti-collapse | §4.3.4 | celt/bands.c, vq.c, cwrs.c |
| `ref/opus/celt/mdct.zig` | inverse MDCT, mixed-radix FFT | §4.3.7 | celt/mdct.c, kiss_fft.c |
| `ref/opus/celt/postfilter.zig` | pitch post-filter | §4.3.7.1 | celt/celt.c |
| `ref/opus/celt/decoder.zig` | CELT frame, de-emphasis | §4.3 | celt/celt_decoder.c |
| `ref/opus/silk/params.zig` | indices, pulses, gains, NLSF, LPC, pitch, LTP | §4.2.7 | silk/decode_indices.c ... decode_parameters.c |
| `ref/opus/silk/core.zig` | LTP and LPC synthesis | §4.2.7.9 | silk/decode_core.c |
| `ref/opus/silk/decoder.zig` | frames, stereo prediction, M/S to L/R | §4.2 | silk/dec_API.c, decode_frame.c, stereo_*.c |
| `ref/opus/silk/wide.zig` | two-word (32-bit) arithmetic | - | silk/macros.h, SigProc_FIX.h |
| `ref/opus/resampler.zig` | SILK 8/12/16 kHz to 48 kHz | §4.2.9 | silk/resampler*.c |
| `ref/opus/decoder.zig` | modes, redundancy, transitions, gain | §4.5 | src/opus_decoder.c |
| `ref/mp4.zig` | Opus sample entry, dOps, trimming | - | ISOBMFF |
| `tools/opusdec/compare.zig` | the conformance metric | RFC 8251 | src/opus_compare.c |

## Buffers

Sizes per channel unless noted; a word is 24 bits, a two-word value 48 bits holding a 32-bit
libopus quantity.

| Stage | Persistent | Per frame (scratch) |
|---|---|---|
| Range decoder | rng, val (two words each), a few counters | - |
| CELT energies | 3 x 21 log energies (old, old log, old log 2), Q10 words | 21 fine-energy fractions |
| CELT shapes | - | X: 2 x 960 words; folding copy 2 x 8 x 78 words; 176 pulse ints |
| CELT synthesis | 2048 + 120 signal words (Q6), de-emphasis memory | the FFT works in place in the output |
| Post-filter | period, gain, tapset of the previous frame | reads back up to 1026 samples |
| SILK | 480 int16 output history; 16 two-word LPC states; 16 NLSFs; gain and pitch memory | 320 pulses; 320 two-word excitation values; 640 two-word LTP residuals; 320 int16 re-whitened |
| Stereo SILK | predictor state, 2 + 2 samples of M/S memory | 322 samples per channel at the internal rate |
| Resampler | 6 two-word all-pass states, 8 FIR samples, 16-sample delay line | a 328-sample batch |
| Opus layer | mode, bandwidth, redundancy flag, final range | 5 ms transition and 5 ms redundant-frame buffers (240 x channels each), 10 ms of SILK output for frames under 10 ms; the caller's output, up to 5760 x channels (one 120 ms packet) |

## Widths

libopus's 16-bit quantities (CELT norms, Q15 gains, SILK's Q12-Q15 coefficients, int16 PCM)
sit in a word at the same Q with 8 bits to spare. Every product is 24 x 24 into the 48-bit
accumulator (`fx.mul`, which `count.zig` counts). Values that are 32-bit in libopus:

| Quantity | libopus | Here |
|---|---|---|
| Range decoder rng, val | 32-bit unsigned | two words; compares, shifts and adds as word pairs. Entropy decoding is exact. |
| `ec_decode` symbol | rng / ft, val / ext | restoring division (see Divisions) |
| `ec_dec_icdf`, `ec_dec_update` | 32 x 16 products | 48-bit accumulator |
| CELT PVQ codeword (`cwrsi`) | 32-bit unsigned table U(N, K) | two-word compares and subtractions against the table |
| CELT signal (`celt_sig`) | 32-bit Q12 | narrowed to Q6 words (PCM x 64, saturated at the word) where stored |
| CELT IMDCT | 32-bit Q12, Q15 twiddles | block floating point: one exponent per transform, Q23 twiddles and window; every butterfly output below 2^23 |
| CELT energies | Q10 16-bit (DB_SHIFT 10), predictor state 32-bit Q17 | Q10 words; the predictor state is below 2^22, so a word |
| CELT de-emphasis, comb filter | 32-bit | one 48-bit sum per output, rounded once |
| SILK LPC polynomial (NLSF2A, LPC_fit), inverse prediction gain | 32-bit Q16-Q30, 32 x 32 products | two-word values, 32 x 32 products as four 16 x 16 partial products recombined in the accumulator (`wide.zig`), bit-exact |
| SILK gains | Q16 32-bit | two words; 32 x 16 products as two partial products |
| SILK excitation, LPC state | Q14 32-bit | two words; each `silk_SMLAWB` tap is two 16 x 16 partial products |
| SILK LTP state | Q15 32-bit | two words, as above |
| SILK random seed | 32-bit LCG | three 16 x 16 products (only its sign is used) |
| Resampler all-pass states | int16 << 10 (27 bits) | two words; each section two partial products |
| Output gain | `celt_exp2` Q16 gain up to 2^30 | gain split into two words, two products per sample |

A first SILK synthesis in single words (output domain, Q7, the gain applied to the excitation)
lost up to 60 LSB against libopus: the LPC filter's DC gain amplifies the different rounding.
It was replaced by libopus's normalised-domain state in two words, which is bit-exact.

## Divisions

sm1 has no divider. Every general division is a restoring division, one compare-and-subtract
per quotient bit (`range.udiv`, `wide.div32`); `count.zig` counts each and its steps. Divisions
by a constant are shifts or a reciprocal product.

| Where | libopus | Here | Per frame |
|---|---|---|---|
| `ec_decode` (CELT and SILK symbols with a non-power-of-two total) | rng / ft, val / ext | `udiv` | a few per frame |
| CELT allocation | band widths, balance (`celt_sudiv`), fine-energy denominator | `udiv`, `sudiv` | per band |
| CELT split angle | itheta * 16384 / qn; (1 + pulses) / n0 | `udiv` | per split band |
| CELT stereo angle (step pdf) | fs / 3 | (fs * 43691) >> 17, exact for fs < 390 | per stereo split |
| CELT gain normalisation | `celt_rcp`, `celt_rsqrt_norm` | the same Newton/polynomial approximations, no division | - |
| SILK NLSF residuals | `silk_DIV32_16` by the weights | `wide.div32` | 10 or 16 |
| SILK `LPC_fit` | chirp numerator / denominator | `wide.div32` | rare (unstable filters) |
| SILK `LPC_inv_pred_gain` | `silk_INVERSE32_varQ` per order step | one 32 / 16 restoring division and a refinement | 10 or 16 |
| SILK gain change | `silk_DIV32_varQ`, `silk_INVERSE32_varQ` | each one 32 / 16 restoring division and a refinement | up to 2 per subframe |
| CBR packets (code 3) | len / count | `udiv` | once per packet |
| Resampler ratio | (Fs_in << 15) / 48000 | computed at compile time | - |

## Operation counts

From `opusdec --count` (`count.zig`): per 20 ms frame, mean and (max) over the stream. `mul`
counts every 24 x 24 product, so a two-word product counts two or four; `div` the restoring
divisions, `div_steps` their quotient bits; `sym` the range decoder symbols and raw reads.

| Stream | Frames | mul | lut | div | div steps | sym |
|---|---|---|---|---|---|---|
| podcast clip, 24k mono, hybrid FB | 2758 | 45090 (55537) | 881 (1280) | 77 (200) | 888 (2433) | 295 (486) |
| podcast clip, 24k mono, CELT FB | 243 | 20991 (28016) | 770 (1129) | 125 (224) | 1251 (2386) | 146 (204) |
| speech fixture, 12k mono, SILK WB | 302 | 26314 (30671) | 366 (849) | 44 (93) | 531 (1311) | 172 (382) |
| speech fixture, 24k stereo, SILK WB | 293 | 38285 (45474) | 524 (1498) | 42 (123) | 510 (1770) | 238 (527) |
| tone fixture, 64k stereo, CELT FB | 201 | 41801 (49804) | 3340 (3550) | 497 (594) | 5972 (6836) | 514 (523) |

For the podcast case that is about 2.3 M products and 44 k division steps per second of audio,
before loads, stores and control. The SILK side's share is dominated by the two-word LPC
synthesis (16 taps x 2 partial products per sample at 16 kHz) and the resampler.

## Validation

`tools/opusdec/gen.sh` builds `testdata/opus/` and prints the table; the RFC 8251 vectors are
checked with `opusdec --demo` and `opuscompare`. `tools/opusdec/fixtures.sh` builds the sm1
tests' packet fixtures, `testdata/opus/*.pkts`, from synthetic signals (lavfi sources, ffmpeg's
libopus): `modes` (hybrid FB, CELT FB, hybrid FB, with the encoder's redundant frames at both
switches), `celt_lm0` to `celt_lm2`, and `silk_nb`, `silk_mb`, `silk_wb` (with LBRR frames),
`silk_wb10`, `silk_wb60`, `silk_dc`.

1. RFC 8251 vectors 01-12, decoded to stereo and to mono: every packet's final range matches
   the encoder's (**MEASURED**), and each decode passes `opus_compare` against `testvectorNN.dec`
   or `testvectorNNm.dec`, as libopus's `run_vectors.sh` accepts. Against libopus 1.5.2 fixed
   built from source the output differs by at most 2 LSB; SILK-only vectors 02-04 are
   bit-identical.
2. MP4 fixtures (ffmpeg libopus: 6 to 128 kbps, `voip`, `audio`, `lowdelay`, frames of 2.5 to
   60 ms, mono and stereo; one afconvert encode): max abs diff at most 12 LSB against ffmpeg's
   PCM, SNR 52 to 79 dB, SILK-only streams bit-identical, `opus_compare` passing on all.
3. The podcast clip (60 s, 24 kbps mono, 92% hybrid): kept samples match ffmpeg's count
   exactly; the host decodes it in 0.08 s (ReleaseFast, Apple M-series), which says nothing of
   sm1. Against libopus fixed it is within 3 LSB (opus_compare 99.1%). Against ffmpeg's PCM it
   passes `opus_compare` with a low metric (10.3%, SNR 49.9 dB): libopus fixed scores the
   same. ffmpeg's decode is libopus float, whose 16-bit output is soft-clipped; the clip is
   mastered hot, and around the few hundred overshooting samples the soft clip reshapes whole
   half-waves. Away from them the SNR to ffmpeg is 81 dB. A fixed-point soft clip is possible
   (one division per clipped half-wave) but is not in libopus's fixed decoder: **OPEN** whether
   the device should have it.
4. Unit tests (`zig build test`): range decoder, TOC and packings, FFT against a DFT, the
   two-word helpers against 64-bit arithmetic, dOps and trimming, and six packets each of SILK,
   hybrid and CELT from the RFC vectors checked against their final ranges.

## sm1 program

Status: the packet path, the range decoder and the whole mono CELT frame through the inverse
MDCT and de-emphasis run on sm1 (opus_packet on a mono CELT-only packet of one 20 ms frame,
code 0, OPK_ST 4), bit-exact with the oracle stage by stage on modes.pkts's 91 CELT frames
(**MEASURED** in x17): the opening, side information, allocation, fine energies,
quant_all_bands (`dsp/lib/opus_bands.sm`, leaves in `opus_bls.sm`: the band loop, folding,
quant_partition's splits as a stack in Y:YQS, compute_theta, the PVQ leaves, noise and
renormalisation), the final energies, anti-collapse, denormalise (block floating point, the
exponent at X:XD_E), the state after the frame (energies, oldLogE history, the next frame's
folding seed from rng), the decode_mem shift, the IMDCT (`opus_mdct.sm`, `opus_syn.sm`) and
de-emphasis into the slot, at every CELT frame size, 2.5 to 20 ms ("Frame sizes"); SILK-only
(10 and 20 ms) and hybrid frames, with the redundant frames, the silent frame and the fades of
mode switches ("Mode switches"). Not yet: packets of several frames (codes 1 to 3) and 40, 60
ms SILK frames, stereo. Every other packet is silence of its length (OPK_ST 3). `zig build sm1` builds `zig-out/sm1/opus.x17i`.

Playing a CELT-only clip (24 kb/s, lowdelay: CELT only; `-vbr off` keeps every packet one
length, which `x17 play` needs, below):

    ffmpeg -i in.mp3 -t 30 -ac 1 -c:a libopus -b:a 24k -vbr off -application lowdelay \
        -frame_duration 20 -f mp4 clip.m4a
    zig build && zig build sm1
    zig-out/bin/opusdec clip.m4a clip.ref.s16 --dump=clip.pkts
    x17 play -p clip.pkts -o clip.s16 -r 48000 -y 0xFD86=60 zig-out/sm1/opus.x17i
    ffplay -nodisp -autoexit -f s16le -ar 48000 -ch_layout mono clip.s16
    zig-out/bin/dspplay clip.pkts | ffplay -nodisp -autoexit -f s16le -ar 48000 -ch_layout stereo -
    zig-out/bin/dspplay clip.pkts --check

`dspplay` stores each packet's own length at Y:0xFD86 before its arm (any VBR clip);
`x17 play` writes Y words once per track, so it plays only a constant-length clip, its
length given with `-y` (**OPEN**, x17: a per-packet length store). On the 30 s podcast clip
(1,501 packets): every frame bit-exact with the post-filter, worst 453,792 bundles a packet,
mean 339,119; real time allows 534,759 (37.4 ns a bundle): 1.58x real time (**MEASURED**,
dspplay, 77a0ab7). The slot is mono (a unit a
sample, Host contract's decision); dspplay writes it on both sides for ffplay, `x17 play`
writes it as it is.

### Host contract

- Mode 3 (fact 960, 961): X 0..0x20FF, Y 0..0x227F and the window Y:0x2400..0x267F, which only
  DSP stores reach. One output slot of 960 stereo frames at Y:0x80 (1920 words), the ring's
  table at Y:0..4 and the entry at Y:5, 6, as ALAC's image (Q33). Output is 48 kHz s16
  interleaved stereo, a mono stream on both sides. 48 kHz is fine: the host sets the DAC's
  rate per track, and a slot's length is samples times the program's channel count, so a mono
  program may output mono (**DIRECT**, coordinator). Decision: mono streams stay mono, 960
  units a 20 ms frame, half the slot and no duplicating loop; stereo streams output
  interleaved. **OPEN** for step 5: a 120 ms packet is 5,760 units mono, past one 1,920-word
  slot; either a frame a slot (six slots a packet) or a larger slot under a custom map.
- P is 16,384 syllables, a hardware ceiling (fact 771; fact 1184: P's usable top is q
  0x3FFF). The init pass is data plus a stub at row 0; the decoder pass loads at row 6
  (`.pass decoder, 6`, x17 20af1df; the host arms it at q24), over the init pass's rows past
  the stub the hardware keeps resident, so its budget is 16,360 syllables
  (`dsp/opus_player.zig` decoder_row, budget).
- The device keeps SRAM across images, so the init pass sets every X and Y word the decoder
  reads before writing it: the stream's state, staged with the tables, and `opus_player`'s
  unset_x and unset_y lists, which zero the first frame's slot and the scratch and table gaps
  that paired loads read on the side (x17's read log over every clip with none of
  them staged, runs closer than 16 words merged). `dsp/test/opus.zig` checks that no read finds an unset word and
  that x17's poison (junk in every unset word) leaves the output byte-identical; `x17 play
  --unset-reads` reports X 0, Y 1 on every clip (Y:0xFD94, the host's status word).
  The music image has its own two lists (unset_music_x, unset_music_y).
- The halt's two shadow bundles run (x17 handbook ch. 9), so the program ends with two nops: without
  them the second one reached past the image's 8 zero syllables into the last image's code, and the
  music image answered no packet after a podcast one (**MEASURED**, chikuma, 7G, 2026-12-26).
  With them (music 7e7d191b, podcast 12ceb3d1) 18 loads in turn, podcast, stereo and AAC, P and
  X/Y never cleared between, answered every packet; all 8 captures compared were exact. The images
  before (e0f9338b, 92cd8af0) hung in the same setup (**MEASURED**, chikuma, 7G, 2026-12-26).
- The packet's length in bytes is the host's store at Y:0xFD86 before each arm (the mono
  map's entry 12, Y:0xFD80..0xFDFF; **DIRECT**, coordinator). The packet arrives bare.
- Fact 1185: a descriptor table the host writes itself takes effect, so a custom X/Y map up
  to the SRAM is possible (X 0x2000 cells plus entry 3, Y to 0x3F7F, plus 0xFD80..0xFDFF).
  Data memory is then no longer the constraint; tables that replace code are preferred.
  Builds and tests stay in mode 3 until a map is chosen ("Wanted map").
- Input: `opusdec --dump=out.pkts` writes bare packets in `x17 play -p`'s framing. The
  program reads every byte with x16.getb (never past the count, fact 784) and stores the
  packet two bytes a word, big-endian, at Y:0x2380 (PKT, at most 1280 bytes, to Y's top; a
  longer packet is read and dropped, and is silence).
- Configure words: `x17 play --mode 3 -y 0xFD80=0x1F -y 0xFD82=16 -y 0xFD83=40 -y 0xFD84=14
  -y 0xFD85=10` is the harness's; the program reads none of them. The stream's sample rate and
  channel count come from the packets' TOC bytes.
- No packet loss concealment, FEC or DTX: an invalid packet is 20 ms of silence, a packet the
  build does not decode is silence of its length (the slot holds at most 20 ms).

### Loudness

No soft clipping on sm1 (libopus's fixed decoder has none, "Validation" 3). Streams for the
device are normalised at encode instead, with ffmpeg's `loudnorm=I=-16:TP=-1.5` before
`libopus`, which leaves the decoded peaks below full scale.

### Memory map

`dsp/lib/opus_map.sm` holds it; tests and the image stage memory through `dsp/map.zig`.

| Memory | Range | Contents |
|---|---|---|
| X | 0x0000..0x0877 | CELT synthesis memory (2048 + 120 words, Q6) |
| X | 0x0878..0x0C37 | CELT shapes, then MDCT coefficients (960) |
| X | 0x0C38..0x0EA7 | CELT folding copy (624) |
| X | 0x0EA8..0x0F57 | PVQ pulses (176) |
| X | 0x0878..0x11D7 | SILK per-frame scratch, over the CELT scratch (2400) |
| X | 0x11D8..0x1A47 | MDCT tables: twiddles for 1920 and 240, the window, FFT twiddles |
| X | 0x1A48..0x201F | PVQ U(n, k), rows 3..14 as two-word values |
| X | 0x2020..0x20FF | scalars: the range decoder (RS), the redundant frame's save, ec_tell_frac's thresholds, CELT's energies (oldEBands, oldLogE, oldLogE2: 3 x 42) and the coarse predictor |
| X | 0x2100..0x2457 | the synthesis's scalars (SX), then the MDCT twiddles for 960 (0x2188) and 480 (0x2368) |
| Y | 0x0000..0x0007 | the ring's header and entry |
| Y | 0x0008..0x007F | scalars |
| Y | 0x0080..0x07FF | the output slot |
| Y | 0x0800..0x0BED | CELT's tables (YT); SILK's state from 0x0970 (SY2: out_buf, the resampler, NLSFs) |
| Y | 0x0C00..0x0FEB | CELT's per-frame blocks (CB, YT2, PVQ rows, QB); SILK's LPC state at 0x0FC0 (SY3) |
| Y | 0x1000..0x1902 | the synthesis's descriptors (YS; M eBands by LM at 0x1282, YT_EBM), quant_all_bands' tables, ec_decode's reciprocals |
| Y | 0x1910..0x2C87 | SILK: scalars and pulses (SY), its 4,041 words of tables (ST), the internal-rate frame |
| Y | 0x2C90..0x2F0F | the packet |
| Y | 0x2F10..0x2F64 | SILK's FIR coefficient streams by rate (ST_RSC, 84), the silent frame's 0xFFFF (OP_FF) |

The mono map (`dsp/opus_player.zig` map_lines) runs Y to 0x2FFF (SRAM 0x18000..0x1DFFF,
fact 1186's formula) and moves X 0x2000..0x247F to SRAM 0x1E000. It works on silicon (fact
1197, **MEASURED**: 2 of 2 runs, no aliasing, the ring intact; descriptor words e2 84007E00,
e3 85809040, e10 C600BE00). Spare for fact 1195's P window: SRAM 0x1F200..0x1FEFF only, 3,328
bytes, about 832 syllables; 0x1FF00..0x1FFFF is entry 12's window and the reboot cell.

### Range decoder

`dsp/lib/opus_rd.sm`: rng and val as two words each, w = h 2^15 + l with 0 <= l < 2^15, so
both halves are positive in a 24-bit word; ec_decode's divisions by restoring steps (one over
33 bits for rng / ft, one adaptive for val / ext). Raw bits are read from the end by bit
position instead of libopus's 32-bit window (the same bits: a frame's storage does not change
after its first raw read). Every operation is a leaf subroutine (one call level), a call
site nine syllables with its arguments in the call's two delay slots. ec_dec_uint and
ec_laplace_decode, which need ec_decode, ec_dec_update and the raw reads in turn, run as
chains: their leaf jumps into the other leaves' bodies with a stage number in X:RS_K, and the
bodies' shared ends (the division's tail, normalize, the raw read) go on to the next stage
instead of returning while it is nonzero, so no body is copied and no call nests.

The state's six hottest words are pinned: `rd_pin`, once per run, points A18..A23 at rng,
val (two words each), the leaves' value and the chain's stage, so each load is one `dld`
(X:[A], its Y side a dummy read of Y:[e15] into s0) and each store one `stx`, where an address
bundle and a four-syllable read took seven. The other words (rem, offs, storage, nbits_total,
ext, the raw-bit position) go through A3 (`lda A3`, then the access). x18.eagu's parked side
write (A16, A17) is below the pins; A24..A31 are not used: a call or return moves A26..A30
(fact 1202, which x17 traps as UndefinedA), and silicon moved A24, A25 after rd_init
(silicon8). lda reaches A1..A30 on silicon.

### CELT frame opening

`dsp/lib/opus_celt.sm` `celt_front`: silence, the post-filter's pitch, gain and tapset, the
transient and intra flags, then unquant_coarse_energy (mono) into X:EB_OLD. pred_coef is a
multiple of 256, so alpha times a Q10 energy, shifted by 8, is an exact one-word product; the
Q17 predictor state and beta's product fit a word for |qi| < 64, which the Laplace decoder's
values stay within on real streams (an overflow there is **OPEN** for hostile ones).

`dsp/lib/opus_side.sm` `celt_side`: tf_decode (tf_change bits, tf_select, tf_res through
tf_select_table), spread, init_caps, the dynalloc boosts, the allocation trim and the
anti-collapse reserve, into Y:CB_TF, CB_CAP, CB_OFFS and the CL_ scalars, and X:XC_BITS (the
bits the allocation shares out, past Y's 16 bits). opus_packet runs it after celt_front.

`dsp/lib/opus_alloc.sm` `celt_alloc`: clt_compute_allocation for one channel (no intensity
or dual-stereo reservation): thresh and trim_offset, the bisection over band_allocation's
rows, bits1 and bits2, interp_bits2pulses' six-step bisection, the skip loop (the only range
decoder reads), the share of what is left per coefficient, then each coded band's fine bits,
priority and the balance carried on. Out: Y:CB_PUL, CB_FQ, CB_FP, CL_CODED, X:XC_BAL. Its
state stays in registers except across the skip bits (psum and total in X, past 16 bits).
The bits per band are Y words: a band's share above 32,767 eighths (4,095 bits) would wrap,
which needs more than one frame's worth at Opus's rates for any band (**INFERRED**: the caps
hold the shape bits under 1,500 bits a band). Two CELT leaves (`dsp/lib/opus_cls.sm`):
cl_udiv_sub (restoring division, ref/opus/range.zig `udiv`) and al_row_sub / al_trim_sub (a
band's bits from a band_allocation row, trimmed).

`dsp/lib/opus_fine.sm`: `celt_fine` (unquant_fine_energy), `celt_final` (the anti-collapse
bit, then unquant_energy_finalise's two priority passes over the bits left). opus_packet
runs celt_fine after the allocation; celt_final waits for the shapes, which come between.

### Size

Measured syllables (x17 asm), the range decoder:

| | leaves | ec_dec_uint a site | ec_laplace_decode a site | with CELT's 5 + 1 sites |
|---|---|---|---|---|
| macros over the leaves (299f389) | 1,123 | 291 | 140 | 2,718 |
| chains, pinned words | 850 (+79 for rd_pin, once) | 9 | 9 | 983 |

The running budget (the decoder pass's syllables, `zig-out/sm1/opus.json`; a stage's share
is the syllables its macro adds at its one site):

| | first cut (62de392) | compacted |
|---|---|---|
| packet path, framing, out_zero, the ring | about 410 | about 410 |
| range decoder: leaves, rd_pin | 929 | 929 |
| cl_pin | | 11 |
| celt_front (flags, coarse energy) | 576 | 493 |
| celt_side (tf, spread, caps, boosts, trim) | 613 | 474 |
| decoder pass | 2,550 | 2,339 |

With the allocation and the fine energies (written to the compacted rules):

| | syllables |
|---|---|
| celt_alloc (+ al_row_sub, al_trim_sub, cl_udiv_sub: 67) | 964 |
| celt_fine | 69 |
| celt_final (not yet in opus_packet) | 148 |
| decoder pass | 3,442 |

The compaction: the band index in s15 (the leaves keep it), the hot frame scalars behind
pinned e registers (one-syllable ldy), total_bits behind a pinned A4, the mono energy maximum
and the coarse loop walking X:EB_OLD by A7 (x02 load and store with the step, instead of an
address bundle per access), rd_tell_sub's narrower contract (s1..s4) so a call's two slots
carry the comparison's operands, and filled delay slots.

Size levers, measured on the decoder pass (x17 asm; handbook "Keeping P small"):

| lever | syllables |
|---|---|
| `stk eN, sM` (st1, one syllable; facts 61, 101) for `x17.sty` (three) | -152 |
| `ealu eN, sM, #1, #5` (two; fact 132) for `x17.mve` (three) | -67 |
| init-pass table generation | 0 |
| decoder pass after both (b927a0b) | 3,442 -> 3,223 |

Init-pass generation saves no decoder syllables: the tables already ship as `.xdata` and
`.ydata`, which cost no P, and the assembler refuses an init pass that reaches row 0x40 (a
stub of about 248 syllables). It would only save load time and image bytes. Whether the init
stub's rows stay resident under the decoder pass, so leaves could live there, is **OPEN**.

The PVQ band (`dsp/lib/opus_pvq.sm`, `dsp/lib/opus_vq.sm`, leaves in `opus_cls.sm`):

| | syllables |
|---|---|
| pu_sub (U(n, k) from X:PVQU through Y:YT_PVQR; rows 0..2 computed) | 68 |
| pvq_cwrs (cwrsi: one search for libopus's three loops) | 204 |
| pvq_unquant (blocks, ryy, collapse mask, rsqrt, gain) + rsq_sub | 143 + 49 |
| pvq_rot (exp_rotation's gain, theta, stride2, the passes) | 302 |
| cos_sub, rot_sub (cosPi2; one rotation1 pass, forward and backward) | 176 |
| the band | 942 |

The four leaves are resident in the decoder pass now (3,516 with them); the three macros
come when quant_all_bands calls them. rotation1's sums are two x18.macf taps from a low
word of 2^23 (exact 48 bits, then the high word is PSHR(., 15)); rot_sub's forward and
backward loops are copies (about 30 syllables to fold), and pvq_rot sites its rot2 pass
twice (about 70 to fold into a loop over the two strides).

Projection (**ESTIMATED**): what is written covers about 1,120 of the oracle's lines
(range.zig, packet.zig, decoder.zig's opening, energy.zig, rate.zig's mono path, cwrs.zig,
vq.zig, mathops.zig's PVQ helpers) in 4,532 syllables (the decoder pass, celt_final and the
three PVQ macros), about 4.0 a line. The oracle without tables is about 4,170 lines (CELT
about 2,900, SILK and the resampler about 1,270); at 4.0 a line the full decoder is about
16,900 syllables, **over** the 16,128 a pass has by about 5%. Options, none cutting a
feature:

- fold the copies named above, and walk e pointers instead of cb_at's address bundles
  (43 sites at four syllables);
- fill the call slots still holding nops (about 200 syllables of nops in the pass);
- tables over code where a map has room ("Wanted map"): SILK's and CELT's derived tables
  (cache_bits, the logN and band widths per LM, PVQ U's rows 0..2, the rotation gains per
  (spread, k, n) class) precomputed into data;
- the DSP stages (IMDCT, comb filter, SILK's LPC synthesis, the resampler) are loops of a
  few dense bundles and should come in under 4 a line; mdct.zig (387 lines) at 2 a line
  would bring the projection to about 16,100;
- the init stub's rows as leaf space, if they stay resident (OPEN, above).

Run time: one band's pvq_unquant with the rotation takes at most 27,056 bundles (n = 176,
the largest), the codeword alone 15,426 (pu_sub's address path per U fetch).

The rest of the CELT frame (x17 asm, `dsp/test/opus_bands.zig`, `opus_celt.zig`, `opus_syn.zig`):

| | syllables | worst bundles a frame |
|---|---|---|
| celt_bands (quant_all_bands, with the PVQ macros and opus_bls.sm's leaves) | 4,014 | 287,935 |
| celt_final, celt_ac, celt_dnm, celt_post | about 900 | 41,054 (ac) + 11,464 (dnm) |
| syn_imdct, syn_clamp | 1,383 | 124,236 |
| decoder pass, CELT through de-emphasis | 11,169 | 453,792 (dspplay, podcast clip) |

Speed: 543,287 to 453,792 bundles worst (podcast clip) by cl_udiv_sub from the quotient's
top bit (x01.norm), ec_decode's rng / ft by a reciprocal table (ft <= 256), SIG_SAT as two
unsigned mins, the steady comb filter on its new taps alone, two-word OR scans, s12-counted
copy loops. Left: rd_dq's val / ext (restoring, about 300 bundles an ec_decode), pu_sub's
row arithmetic (PVQ, 60K on the worst packet), the FFT's twiddle pass, lcg_rand.

A smaller resampler (**not implemented**): RFC 6716 4.2.9 leaves the SILK resampler
non-normative, so a custom 3x polyphase 16 to 48 kHz FIR (one 8-tap phase set, no
fractional delay table, WB only) could replace libopus's silk_resampler for hybrid and SILK
WB, accepted by opus_compare on the RFC 8251 vectors instead of bit-exactness. Estimated
saving against the libopus resampler port (its 2x IIR up, the FIR interpolator, the
coefficient tables and the rate dispatch): about 350 of about 600 syllables, and about 40%
of its bundles (one MAC a tap, no IIR stage); the tables shrink from about 400 Y words to 24.

P fallback (fact 1195, x17 1e2c917, not pinned yet): descriptor entries 0 and 1 map P
windows (`.map p address=LO-HI [base=B]`), so a pass may reach row 0x1FFF, the extra code
sharing the 128 KB SRAM with X and Y at 4 bytes a syllable. If the decoder pass overflows
16,128 syllables, the mono map's spare SRAM (0x1F200..0x1FEFF, about 832 syllables, fact 1197) takes a P
window instead of cutting a feature.

### Frame sizes

Every CELT frame size runs through one code path, parametrised by CL_LM (0..3, N = 120 << LM
samples; RFC 6716 4.3, ref/opus/celt/decoder.zig): the side information, allocation and
energies read their LM rows; quant_all_bands, anti-collapse and denormalise take M eBands
from Y:YT_EBM's row for LM (rows of 32: eBands << LM, then N at 22; Y:CL_EBM points at it);
the synthesis keeps N and decode_mem's first output sample (2048 - N) in Y:SV_NF, SV_A0.
The inverse MDCT is one descriptor-driven routine: a record per (LM, transient) at Y:YS_REC,
chosen through Y:YS_SZI[2 LM + transient], gives the transform (one of 2N, or M of 240) and
its blocks; the FFTs of 480, 240, 120 and 60 points share stage lists, and since each one's
first radix is 5, the bit-reversal table holds only each group of five's first point (180
words for all four). The post-filter makes its second comb call only when LM > 0 and on
LM 0 carries old = current; the old period is not raised to 15 in the state (the oracle
does), only where the comb reads it.

CELT-only clips at each size (24 kb/s, lowdelay, 20 s of a podcast from 600 s,
`dspplay --check`, **MEASURED**):

| frame | packets | differ | worst bundles | mean | real time allows |
|---|---|---|---|---|---|
| 2.5 ms (NB) | 8,001 | 0 | 69,665 | 66,179 | 66,845 |
| 5 ms (FB) | 4,001 | 0 | 160,871 | 134,072 | 133,690 |
| 10 ms (FB) | 2,001 | 0 | 265,060 | 201,342 | 267,380 |
| 20 ms (FB) | 1,001 | 0 | 468,741 | 344,664 | 534,759 |

At the base clock 2.5 and 5 ms frames run at about real time (1.01x, 1.00x on their means,
their worst packets over); the clock divider's slack (fact 1198) covers them. The decoder
pass grew from 11,169 to 11,213 syllables (+44) for all four sizes.

The redundant frame of a SILK or hybrid packet (RFC 6716 4.5.1) is a 5 ms CELT frame on the
same state, decoded by `celt_frame` (`dsp/lib/opus_celt.sm`), the macro that also decodes a
CELT-only frame, so it must stay one site in the program. Its contract:

- in: Y:CL_LM = 1, CL_START = 0, CL_END by the packet's bandwidth (13, 17, 19, 21), CL_LEN =
  the redundant bytes; X:RS_FB = their first byte in Y:PKT (the packet's byte 1 + the main
  frame's bytes), the range decoder's storage (X:RS_STOR) = CL_LEN;
- out: Y:OUT .. OUT + 239, the frame's 240 samples; the range decoder's rng (the redundant
  frame's final range); the CELT state advanced as libopus's (energies, decode_mem, the
  post-filter, de-emphasis);
- the caller saves the main frame's range decoder in X:RS_SAVE before and the 240 samples
  out of the slot after (the main frame then writes the slot), and resets the CELT state
  first where libopus does (SILK to CELT without celt_to_silk).

### Mode switches

`dsp/lib/opus_main.sm` decodes a frame as decoder.zig `decodeFrame` does (RFC 6716 4.5): SILK
first (silk_reset after CELT or before any frame), the redundancy flags (`op_redflag`), then
every CELT frame through the one `celt_frame` site, by Y:OP_CJ: 1 the redundant 5 ms frame
before the main one (celt_to_silk; the main frame's range decoder copied to X:RS_SAVE and back),
2 the frame's own CELT (hybrid from band 17, adding onto SILK's samples; CELT after another
mode without redundancy from a reset) or, for SILK after hybrid, the silent 2.5 ms frame on
the bytes {0xFF, 0xFF} (Y:OP_FF, staged), added onto SILK's, 3 the redundant frame after
(redundancy without celt_to_silk, from a reset). Redundant frames decode into Y:OP_RBUF (over
SILK's pulses, dead by then). Then the fades (smoothFade over 2.5 ms, `op_fade_sub`): the
redundant frame's second half into the frame's last 2.5 ms (3), the redundant frame's first
half copied and its second faded into the frame (1, when the frame before was not SILK or had
redundancy after it), and the transition from silence (the frame's first 2.5 ms silent, the
second fading in; a 2.5 ms frame fades in whole). The TOC's frame size, mode, end band and
SILK rate come from one staged table, Y:YT_CFG, by config.

Clips (`dspplay --check`, x17 5cf0e62, 16,203 syllables, **MEASURED**):

| clip | packets | differ | worst bundles | mean |
|---|---|---|---|---|
| hybrid (podcast, hybrid and CELT with switches) | 1,501 | 0 | 736,114 | 525,563 |
| modes (switches, redundancy) | 160 | 0 | 734,989 | 443,199 |
| CELT clip (podcast) | 1,501 | 0 | 471,371 | 362,167 |
| silk_nb, silk_mb, silk_wb, silk_wb10 | 60 to 80 | 0 | 494,216 | |
| silk_dc | 101 | 0 | 548,005 | 492,339 |
| celt_lm0, lm1, lm2 | 480, 240, 120 | 0 | 212,204 | |
| silk_wb60 (60 ms: over a slot, silence) | 20 | 20 | | |

The worst hybrid packet is under fact 1199's ceiling (1.07M bundles a 20 ms frame) and over
the base clock's 534,759.

### Wanted map

Fact 1185 allows a map of the host's own making. What the full decoder would want, X in
24-bit words, Y in 16-bit words (**ESTIMATED** from libopus's state and the oracle's
tables):

| | X | Y |
|---|---|---|
| CELT synthesis memory, 2 channels (2048 + 120) | 4,336 | |
| shapes and MDCT coefficients, 2 channels | 1,920 | |
| folding copy (norm), 2 channels | 1,248 | |
| PVQ pulses, MDCT/FFT tables, PVQ U rows 3..14 | 176 + 2,160 + 1,494 | |
| CELT energies, predictor, range decoder, scalars | 512 | 256 |
| SILK state, 2 channels (LPC, LTP history, NLSF), and its frame scratch | 2,400 | 1,280 |
| resampler state and its FIR history, 2 channels | | 512 |
| byte and word tables (CELT, SILK icdfs and codebooks) | | 7,000 |
| output slot, a 20 ms stereo frame | | 1,920 |
| the packet (a 120 ms code 3 packet of 1275-byte frames, two bytes a word) | | 3,825 |
| total | about 14,250 | about 14,800 |

Mode 3 has 8,448 X and 8,832 + 640 Y words, so stereo, 120 ms packets and SILK need the
custom map: X up to 0x2000 cells plus entry 3, Y to 0x3F7F with the packet in the window.
Until it is chosen, builds and tests run in mode 3, mono, a frame a slot.

### Music image

A second image from the same source for music (`zig build sm1` makes `opus_music.x17i`;
dsp/opus_player.zig `Variant.music`, its hooks in lib/opus_music.sm): CELT only. libopus's
music encodes (`-application audio`, 64, 96 and 128 kbps stereo, one track) are CELT
throughout: fullband, 20 ms, one frame a packet, stereo (64 kbps: 31 of 19,564 packets
super-wideband) (**MEASURED**, opusdec). A SILK or hybrid frame is silence of its length; the
podcast image keeps every mode. The host picks the image per track (**OPEN**, chikuma).

Stereo in those encodes (twin, the same track): intensity from band 15 (64k), 19 (96k), 20
(128k), 168 frames at band 0; dual stereo in 684 frames (3.5%); so every stereo path of
bands.zig runs. Per 20 ms frame against a mono 24 kbps CELT stream (mean, max), 128 kbps
stereo takes 2.1x the products (45,194, 63,029), 3x the symbols (424, 796) and 6x the
division steps (7,414, 14,456); the mono stream's 342,487 bundles mean (481,192 worst) put
stereo at about 2.5 to 3.5 times that: the faster clock, not divider 3. X for two channels
(synthesis memory, shapes, folding, tables) is about 11.8K words, past mode 3's 8,448: the
custom map is `music_lines`: channel 1's X at 0x2800..0x36FF lies over SRAM that only the
podcast image's SILK uses (as X or as Y) and over fact 1197's spare; none of it is on P's lanes.

The image decodes stereo and mono CELT to interleaved stereo, bit-exact with the twin at two
channels on every `celt_*` fixture (**MEASURED** in x17). Bundles
a 20 ms packet: 64 kbps mean 713,042, worst 832,852; 128 kbps mean 900,953, worst 1,158,853;
real music at 160 kbps mean 0.92 to 1.05 million, worst 1.38 million. The inverse MDCT is
about 20% of it and no single routine passes 9%.

On the device (chikuma rig, 2026-12-22, image bf43660a, sm1 divider 0 and 3) seven clips are
bit-exact, both channels, every sample the capture held (**MEASURED**; shortframes: 352,800 of
364,800 compared). Engine time a packet, mean / worst:

| clip | divider 0, ms | divider 3, ms |
|---|---|---|
| stereo 96 kbps, 20 ms (2 clips) | 6.91 to 7.38 / 9.49 | 27.5 to 29.3 / 37.6 |
| stereo 160 kbps, 20 ms (3 clips) | 8.71 to 9.96 / 12.61 | 34.6 to 39.5 / 50.0 |
| mono, 10 ms | 2.56 / 3.23 | 10.2 / 10.6 |
| 2.5 to 20 ms, mono and stereo | 2.54 / 6.89 | 10.1 / 27.5 |

So stereo music plays in real time at divider 0, its worst packet at 63% of 20 ms, and not at
divider 3.

That image and the faster 43f42681 kept channel 1's X on P's lane tops (questions.md 56), and
there it came back wrong now and then at divider 0, on sax160k (240,000 samples a run), always
in channel 1 only (**MEASURED**, chikuma rig, 2026-12-22): 43f42681 in 8 of 58 runs, f562682d
(lanes 0 to 2 only) in 1 of 20; bf43660a 0 of 23, 43f42681 at divider 1 0 of 21.

Two loops reproduce it outside the decoder. First, comb_run's cross-fade loop `sm` (x17's copy,
20,000 passes a run, divider 0): in place on lane 1 with its x load at q 6 mod 8, where the
image has it, 45 bad passes in 3 runs; the other seven alignments none, one run each. With one
nop after the load, or its stores in plain X, none in 2 runs each. On lane 3 it fails rarely, on
lanes 0 and 2 it has not failed.

The wrong spectrum words (channel 1's odd coefficients 768 to 799, lane 3) match a second
loop, the stereo merge `mlr`, r and l + r in place on the lane (x17's copy, 20,000 passes a run,
divider 0, **MEASURED**, chikuma rig, 2026-12-22). 43f42681 had it at q 7952, 0 mod 8, r on lane 3:

| `mlr`'s start, q mod 8 | lane 3, bad passes a run | lane 1, bad passes a run |
|---|---|---|
| 0 | 909, 976, 1,024 (other data 1,451, 2,003) | 76 |
| 4 | 493 | 3, 2, 0 |
| the six others, one run each | 0 | 0 |

In plain X it is clean in 3 runs. Every logged error is at an odd address, most a single bit. l - r,
stored in plain X, is right, so the loads look right and the store to the lane is the likely
fault; a bad read-back is not excluded (**INFERRED**). The decoder
with only `mlr` moved was not run. The full rule is **OPEN**, and any edit can
move a loop to a bad alignment, so no X goes on P's lanes; the map above has the same bundle
counts in x17.

With the map above (image c38b6696) the fault is gone: sax160k at divider 0, 60 runs of each image
in turn, 0 runs wrong against 6 for 43f42681, all six in channel 1 (**MEASURED**, chikuma rig,
2026-12-22). All seven clips are bit-exact on it at dividers 0 and 1, one run each
(besides sax160k's 60, and 10 more of shortframes at divider 1), over their full length except
shortframes (352,800 of 364,800 samples).
Engine time a packet, mean / worst:

| clip | divider 0, ms | divider 1, ms |
|---|---|---|
| sax160k | 7.96 / 9.19 | 15.8 / 18.2 |
| electro160k | 7.32 / 9.49 | 14.5 / 18.9 |
| chip160k | 7.06 / 10.2 | 14.0 / 19.2 |
| electro96k | 6.17 / 7.69 | 12.3 / 15.3 |
| rock96k | 5.81 / 7.53 | 11.6 / 15.0 |
| mono_10ms | 2.24 / 2.34 | 4.46 / 4.74 |
| shortframes | 2.14 / 6.08 | 4.24 / 12.1 |

So on these clips every 20 ms packet decodes within 20 ms at divider 1 too, by 0.8 ms at the worst.

Faster image (1fc707de): tw[0]'s points
skip the twiddle product, SIG_SAT runs only when a block's exponent does not bound its output, music's
de-emphasis adds nothing onto the slot, tighter copy, scale, rotation and merge loops. Bundles a
packet, mean / worst, c38b6696 then this one:

| clip | c38b6696 | 1fc707de |
|---|---|---|
| sax160k | 841,218 / 974,514 | 749,840 / 885,440 |
| electro160k | 773,627 / 1,006,013 | 685,456 / 924,850 |
| chip160k | 747,328 / 1,027,008 | 661,087 / 946,666 |
| rock96k | 616,586 / 799,633 | 532,282 / 724,002 |

`celt_stloud.pkts` (synthetic square waves, up to 2x full scale) tests the SIG_SAT rule: with it never
armed, 68 of its 81 packets are wrong. Sizes: music 12,323 syllables, podcast 15,965 of 16,360.

On the device (chikuma rig, 2026-12-23) 1fc707de is bit-exact on the seven clips and celt_stloud at
dividers 0 and 1, one run each, on 60 more runs of sax160k and 20 more of mono_10ms at divider 0
(**MEASURED**; c38b6696 in turn with it, the same counts, also 0 wrong). Engine time a packet, mean / worst:

| clip | divider 0, ms | divider 1, ms |
|---|---|---|
| sax160k | 7.08 / 8.36 | 14.07 / 16.53 |
| electro160k | 6.46 / 8.70 | 12.85 / 17.27 |
| chip160k | 6.23 / 8.91 | 12.36 / 17.76 |
| electro96k | 5.33 / 6.91 | 10.59 / 13.73 |
| rock96k | 5.01 / 6.80 | 9.94 / 13.52 |
| mono_10ms (20 later runs) | 1.93 / 2.65 | 3.85 / 6.10 |
| shortframes | 1.91 / 5.21 | 3.79 / 10.38 |
| celt_stloud | 5.97 / 7.30 | 11.88 / 14.48 |

All of these ran at CPU level 0 (USB attached). On battery with the backlight off playback settles at
CPU level 1, where the divider 0 the player asks for gives about 18.5 ns a bundle (fact 1199; chikuma,
2026-12-23): the divider 1 column is the estimate for real use, worst 17.76 of 20 ms (**INFERRED**; no
Opus run at level 1 yet).

Two minutes of chip160k (its 125 packets looped 48 times) on a 7G on USB, level 0, divider 0, 2026-12-25:
6,000 packets, mean 6.22 ms, worst 9.58, none over 23 ms; the feeder had 9 passes over 23 ms, cause not
looked at (**MEASURED**). The worst is above the short run's 8.91, so at level 1 it would be about 19.2
of 20 ms (**INFERRED**). The battery run is still to do.

Rare single packets take 48 to 69 ms on either image (sax160k: 3 of 60 runs each), output still
right: a stall outside the image is likely (**INFERRED**), its cause is **OPEN**. One such packet, 66 ms, in
mono_10ms's first run did not come back in 20.

The podcast image with the same changes (76a09bc7) is bit-exact at divider 0 in 20 runs each of
trigger20s (packets about 285 to 469), celt, hybrid and silk_wb: mean 2.82, 2.69, 4.19, 2.79 ms;
the usual worst of a run about 8.9, 5.7, 5.6, 4.18 ms, as 0c8cf054 on the last two (**MEASURED**).

Wide-word images (1aa323d: music e0f9338b, podcast 92cd8af0): loads, stores, compares and pointer
steps share a bundle with ALU work (x17 handbook 1007, 1894, 1953, 1965, 1968), CELT's split frames are
addressed through R12, SILK's stability check runs on sums. Worst bundles a packet, 1fc707de's sources
then these: chip160k 946,666 and 787,591, trigger20s 961,311 and 523,061. Sizes: music 11,975
syllables, podcast 15,833 of 16,360.

On the device (chikuma rig, 7G, level 0, 2026-12-26) no captured sample is wrong (**MEASURED**): the seven
clips and celt_stloud at dividers 0 and 1, chip160k twice from one load, sax160k 20 more times at
divider 0. The shortframes capture stops 3% before the clip's end. Engine time a packet, mean / worst:

| clip | divider 0, ms | divider 1, ms |
|---|---|---|
| sax160k | 6.23 / 7.18 | 12.39 / 14.24 |
| electro160k | 5.69 / 7.39 | 11.29 / 14.69 |
| chip160k | 5.46 / 7.44 and 7.71 | 10.82 / 14.74 |
| electro96k | 4.78 / 5.98 | 9.50 / 11.88 |
| rock96k | 4.50 / 5.75 | 8.93 / 11.39 |
| mono_10ms | 1.80 / 2.51 | 3.57 / 3.82 |
| shortframes | 1.76 / 4.72 | 3.49 / 9.37 |
| celt_stloud | 5.30 / 6.31 | 10.54 / 12.53 |

One of the 20 sax160k runs had a worst packet of 8.14 ms. Two minutes of chip160k: 6,000 packets, mean 5.46 ms,
worst 8.42, none over 23 ms, no underrun, so about 16.8 of 20 ms at level 1 (**INFERRED**; the battery run is
still to do). Podcast at divider 0: trigger20s, celt, hybrid, silk_wb and eight windows (about 10%) of a
five-minute episode, worst 5.43 ms; x17 decodes all 15,002 packets of that episode exactly.

Faster inverse MDCT (9bd6918: music fa9680e6, podcast 9b5c59e6): each FFT stage's headroom from an OR
of squares, one bundle a word instead of two, and adds and shifts beside loads and multiply-accumulates
(x17 handbook, 0x18 class 111). x17's mean bundles a packet: chip160k 578,396 to 555,914, sax160k
658,887 to 635,246. On the device (chikuma, 7G, level 0, 2026-12-26) all 24 captures were exact
(**MEASURED**), among them 12 of sax160k and podcast, stereo, podcast, stereo with P not cleared; the
shortframes captures stop at 8 s. Mean / worst, ms:

| clip | divider 0 | divider 1 |
|---|---|---|
| sax160k | 6.02 / 6.96 | |
| chip160k | 5.25 / 7.28 | 10.42 / 14.41 |
| electro96k | 4.57 / 5.82 | |
| shortframes | 1.70 / 4.49 | 3.37 / 9.22 |
| celt (podcast) | 2.30 / 4.51 | |
| hybrid (podcast) | 3.40 / 4.41 | |
| silk_wb (podcast) | 2.19 / 3.04 | |

Never store s0 to clear a word: a Y store of it writes the last X word read << 8, cut to 16 bits, but
right after some loads (x17 kit 735, **MEASURED**). An earlier build cleared the split's half flag so and
decoded differently on every play.

**OPEN**: twice (2026-12-22 and 2026-12-23) the iPod's soft reboot after a long series of test loads
(about 197 the second time, c38b6696, 1fc707de and 76a09bc7 mixed) failed at the same boot step,
with no panic text. Twenty reboots after shorter use booted. The cause, and any part of these images in it, is
unknown.

| | decoder pass syllables |
|---|---|
| podcast image (opus-slots) | 15,244 |
| music image, mono CELT, SILK's leaves and code left out | 9,709 |
| music image, stereo CELT | 11,630 |

### Twin and tests

The oracle already computes at sm1's widths, so the twin is the oracle itself plus the
layout of its state in sm1 memory. `ref/opus/range.zig` reports every top-level operation to
a diagnostics tracer (like `count.zig`); `dsp/test/opus_rd.zig` decodes the 160 packets of
`testdata/opus/modes.pkts` (hybrid, CELT and the redundant frames of the switches between
them) with the oracle, replays every operation in order on sm1 and checks each result and
rng, val after it: all equal. `dsp/test/opus_celt.zig`
runs the CELT opening on its 91 CELT-only frames from the oracle's energies before
each, against the oracle's own steps restated, and checks the flags, the 21 energies and rng.
`dsp/test/opus_twin.zig` restates the oracle's mono CELT frame (celt/decoder.zig `decode`)
with a snapshot after each stage, checked word for word against `decode` on those frames;
the stage tests stage the snapshot before a stage into sm1 memory and compare the one after.
`opus_side.zig`, `opus_alloc.zig` and `opus_fine.zig` are those stage tests (all 91 frames
equal: tf_res, spread, caps, boosts, trim, reserve; bits, fine_quant, fine_priority, balance,
coded bands; the fine and final energies, the anti-collapse bit; rng, val and the cursors
after each). A test in `opus_celt.zig` runs the whole program (packet, framing, range
decoder initialisation, the stages to the fine energies) on each frame against the twin:
worst 72,869 bundles a frame so far (**MEASURED** in x17).
`dsp/test/opus_pvq.zig` decodes 1,920 random valid (n, k) codewords on range decoders over
the clip's packets against cwrs.decode, and `dsp/test/opus_vq.zig` 1,280 bands (random n, k,
B, gain, spread) against vq.unquant: pulses, shape, collapse mask, rng and val all equal.
Silicon caution: MULT16_16_Q15 is `x16.mul a, b << 8, #1` (a b >> 23, the floor in x17);
its rounding of a negative product on the device is unmeasured (**OPEN**), and rcp, cosPi2
and the gain lean on it.

### SILK

`dsp/lib/opus_silk.sm` (macros) and `dsp/lib/opus_silks.sm` (leaves, after the last halt):
RFC 6716 4.2, mono, NB, MB and WB, then libopus's resampler to 48 kHz (4.2.9). Tables
staged by `dsp/silk_stage.zig`, which `opus_player.stage` calls. `dsp/test/silk_sm1.zig`
runs it on seven streams (silk_wb, silk_wb10, silk_wb60, modes.pkts's hybrid frames,
silk_nb, silk_mb, silk_dc; 490 calls) against the oracle: indices, pulses, the parameters, xq, the
LPC and LTP state, out_buf, the resampler's state and all 48 kHz samples equal
(**MEASURED** in x17).

v0.2.0's image let some unstable LPC filters pass as stable: its limit in LPC_inverse_pred_gain was 256
too high (Q24, 0.99975 is 16,773,022). On a 20 s podcast clip it is wrong on 19 packets in a row,
451 to 469, by up to 1,899, in x17 and the same on the device (**MEASURED**, chikuma rig,
2026-12-22, divider 0, one run). The corrected image 0c8cf054 is exact
in x17 on the whole clip and on 5 minutes of the episode (15,002 packets). On the device at
divider 0 it equals the reference on the clip's packets 282 to 520 (3 captures) and on 8 captures
over the 5 minutes (1,477 packets), and the shipped image's output on celt, hybrid and silk_wb, 20
runs each of 352,800 samples. Engine time a packet there, mean / worst ms: celt 3.01 / 6.11, hybrid
4.50 / 5.95, silk_wb 2.78 / 4.18. Divider 0 is
what chikuma's player asks for on an Opus track (chikuma, 2026-12-22); 3 runs a clip through that
path are exact at the same times. Slower dividers are not measured on this image.

Entry, `silk_decode()`: one 10 or 20 ms SILK frame.

- In: the range decoder initialised on the frame and pinned (rd_pin, s14 = 1), positioned at
  the SILK layer; Y:SK_RATE the internal rate in kHz (8, 12, 16 from the TOC's bandwidth; 16
  in hybrid); Y:SK_PMS the packet's frame duration in ms (10, 20, 40, 60); Y:SK_FIRST 1 on a
  packet's first call (it reads the VAD and LBRR header and the LBRR frames then); Y:SK_OUTA
  the Y address where it stores 480 (10 ms) or 960 (20 ms) 48 kHz samples.
- Calls: a 40 or 60 ms SILK packet is 2 or 3 calls, SK_FIRST 1 only on the first.
- Out: the samples stored at SK_OUTA (stores, not adds: in hybrid CELT adds its own after
  it); SK_NFD counts the packet's frames. The range decoder is left just past SILK's last
  symbol: in hybrid CELT continues on the same decoder at start band 17 (RFC 6716 4.3,
  4.5.1's redundancy flag read after SILK).
- Reset: `silk_reset()` once at init and wherever libopus resets SILK (a CELT-only packet
  followed by SILK or hybrid, a decoder reset). A rate change inside SILK is handled by
  sk_newrate (out_buf, LPC state, the resampler zeroed) as libopus does.
- Clobbers: every s, e6, e7, e11..e13, A3, A5..A15; keeps e2, e3, e5, e9, e10, A4 (cl_pin),
  A18..A23 and e15 (rd_pin).

Memory (mode 3 map):

| | range | words |
|---|---|---|
| Y scalars, pulses, SILK's tables (3,993), the frame xq | 0x1000..0x2346 | 4,935 |
| Y out_buf, s_mid, delay_buf, s_fir, NLSF, LTP and gain state | 0x0970..0x0BEC | 637 |
| Y LPC state (two-word), s_iir (two-word), the FIR's streams by rate | 0x0F80..0x0FFF | 128 |
| X per-frame scratch, over CELT's scratch (free between frames) | 0x0878..0x1153 | 2,300 |

Size and time (**MEASURED** in x17; syllables are the macros over a program that already
holds the leaves, worst bundles a call over the six streams):

| | syllables | worst bundles |
|---|---|---|
| header, indices, pulses | | 72,671 |
| + gains, NLSF, LPC, pitch, LTP | 3,175 | 177,629 |
| + excitation, LTP and LPC synthesis | 4,634 | 368,747 |
| + resampler, the entry | 5,366 | 424,289 |

By macro alone: silk_setup 146, silk_entropy 824, silk_params 2,205, silk_core 1,459,
silk_resample 727; the leaves (sk_mul_sub, sk_div_sub) 120.

The worst call is about 0.8 of a 20 ms frame at the default clock (534,759 bundles), so a
hybrid frame (CELT from band 17, about 250K) needs the faster clock. In the worst call the
leaves take about 82K (sk_mul_sub 52K, mostly sk_scale's gain_adj over the LTP state), the
LPC and LTP tap loops 46K, the LTP rewhitening about 40K, the resampler about 55K, and the
two-word glue of the per-sample loop most of the rest. Levers, not written, each costing
syllables: unrolled tap loops, smulww inline in sk_scale, the per-sample loop split by
signal type instead of tested per sample.

Not modelled: libopus's saturating adds and shifts that a valid stream never reaches
(addSat32, lshiftSat32, the LPC synthesis's wrap); a hostile stream may diverge there.

Size lever, not written: a 3x polyphase upsampler in place of libopus's resampler. RFC 6716
4.2.9 leaves the resampler non-normative, so any filter of adequate quality conforms, and
acceptance would be by `opus_compare` against the reference vectors, not bit-exactness.
libopus's path is up2 HQ (two chains of three all-pass sections) then a 12-phase, 8-tap
fractional FIR stepped by a Q16 index, batched through delay_buf; its macro is about 730
syllables (silk_resample) plus 84 table words. A fixed-ratio polyphase FIR (L = 48 /
fs_kHz phases: 3 for WB and hybrid, 4 for MB, 6 for NB; about 24 taps a phase over a
continuous history) drops the all-pass chains, the fractional index and the batching:
**ESTIMATED** 150 to 200 syllables, saving about 530 to 580, with 72 to 144 coefficient words
in X. With the taps unrolled as x03.tap chains it would also cost about 30 to 40 bundles an
output, about 40K a 20 ms frame against the current path's roughly 55K.

## Open questions

- Packets of several frames (codes 1 to 3) and 40, 60 ms SILK: one ring publish per 20 ms of
  output (the 1,920-word slot kept) waits on the host taking several publishes per arm; the
  framing and the frame loop need about 110 syllables the decoder pass does not have (29
  spare at 16,331).
- Q39: does the device's audio path accept 48 kHz, or must Opus output be resampled (to
  44.1 kHz) on sm1 or the host?
- Soft clipping: decided against on sm1, see "sm1 program".
- Loss concealment: the device's behaviour on a missing packet is not defined here.

## References

- [RFC 6716](https://www.rfc-editor.org/rfc/rfc6716), [RFC 8251](https://www.rfc-editor.org/rfc/rfc8251)
  and its test vectors.
- [libopus v1.5.2](https://github.com/xiph/opus/tree/v1.5.2), `third_party/libopus`.
- [Encapsulation of Opus in ISO Base Media File Format](https://opus-codec.org/docs/opus_in_isobmff.html).
