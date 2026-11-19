# 2026-11-19: An HDZero live view on the P4

## Question

From the design review's sections 4-5: what does one record row cost at 8x8 and 4x4 from internal RAM, can a 4x4 strip decoder give a 480x360 live view at 60 fps, and can HDZero be re-coded to JPEG for the P4's JPEG engine?

## Setup

- Commits: snnu (half-size decoding and `bench=1`) through rtxx (fast JPEG re-coding)
- Bitstream: none needed; the P4 decodes uploaded words
- Boards: the pinned p4vrx P4
- Wiring changes from `../wiring.md`: none

## Method

As [the decode speed note](2026-11-19-p4-hdzero-decode-speed.md): `hdz_sb.v`'s simulated words for 195448 at +1 bin uploaded, then `hdz run src=slots` with `bench=1` (one record row decoded 20 times from internal RAM, by the cycle counter), `half=1` (the strip decoder at 4x4) or `jpeg=Q` (each frame re-coded to JPEG, then decoded by the JPEG engine to YUV422 and to RGB565). On the Mac, full-size frames byte for byte against the commit before; half size against the full decode averaged 2x2; JPEGs through Pillow against our own decode at the coded size.

## Results

A record (2 luma and 2 chroma blocks), cycles from internal RAM, row 45:

| Change | Terms only | 8x8 | 4x4 |
| --- | --- | --- | --- |
| Start | 6,325 | 10,696 | 8,748 |
| Slot bits packed 32 to a word, two-shift reads | 5,449 | 9,746 | 7,832 |
| Bits built four slots at a time; 4x4 keeps only its corner | 5,298 | 9,416 | 6,939 |
| A group's magnitudes read in one go | 4,776 | 9,217 | 6,814 |

Unpacking the terms is most of a record at either size, so the 4x4 IDCT saves about a quarter. The 4x4 picture is 35-48 dB (Y) and 53-60 dB (chroma) from the full decode averaged 2x2. A 64-bit or two-bit-refill reader was slower than the byte-per-bit one it replaced.

Whole 720p60 frames on both cores, display conversion included: full size 81 ms, 4x4 64 ms; the row output to the PSRAM frame is about 10 ms of that (4M cycles a core), and a table for the range expansion saved 1 ms. With the stream's 26 ms the 4x4 live view runs about 90 ms a frame, 11 fps.

JPEG: a record is a 4:2:2 MCU and the IDCT is JPEG's. Terms requantised with the range expansion folded in, Annex K Huffman tables, a restart marker a row: 138-213 KB a frame (AC quantiser 2-4), 34-47 dB from our own decode through Pillow (DC must stay within baseline's 1023, or a DC difference needs category 12). On the P4 the JPEG engine decodes a 960x720 frame in 8.5 ms to RGB565 and 10 ms to YUV422. Re-coding took 237 ms a frame at first (a division for every term, one core); terms straight to their zigzag places by one factor each and a half frame a core make it 67 ms.

## Verdict

Open. Neither path reaches 60 fps: both are bound by unpacking the terms, about 4,800 cycles a record, 13M cycles a frame a core. JPEG is the better of the two (full resolution, about 15 fps, the engine doing the IDCT and colour in 9 ms, and MJPEG for UVC and DVR for free) against the 4x4 strips' 11 fps at quarter size.

## Next

- The JPEG path live: re-code frame N while the engine decodes N-1, PPA to the LCD.
- 60 fps needs the term unpacking off the CPU: in hardware, which the full Nano can't take.
