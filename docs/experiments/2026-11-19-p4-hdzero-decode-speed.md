# 2026-11-19: HDZero decode speed on the P4

## Question

How fast can the P4 turn stage B's slots stream into a picture, and what limits it?

## Setup

- Commits: uxpo (integer IDCT) through lvno (slots straight from the words)
- Bitstream: Nano `hdz_top` build 8 or `fm_top` 6; the test doesn't use the Nano
- Boards: the pinned p4vrx P4
- Wiring changes from `../wiring.md`: none

## Method

`hdz_sb.v`'s simulated bus words for the event's 195448 at +1 bin (`models/hdz_sb_check.py --top --kshift=1`, 1,045,629 words, 2,000 symbols, 3 frames of 720p60) uploaded with `hdz upload`, then `hdz run src=slots frames=3 show=0`; its info line times the stream (parse and assembly) and codec stages. Each change was checked on the Mac first: `hdzrx_host` frames byte for byte against the change before, on 191225, 193638 and 195448 (the integer IDCT against the float one by RGB difference), and the strip path against the planes by a harness on 193638's slot dumps, concealment included.

## Results

Codec per 720p60 frame on the P4 (5,400 records, 21,600 blocks):

| Change | Codec |
| --- | --- |
| Float IDCT (start) | 619 ms |
| Integer IDCT (libjpeg jidctint, Q2 terms, no-AC shortcuts); RGB within 4 levels of float, mean 0.04 | 260 ms |
| Luma terms unpacked straight-line, not through a table built per block | 244 ms |
| Records in two halves on both cores, concealment after | 139 ms |
| Four-input IDCT for chroma (its terms stay in rows and columns 0-3) | 134 ms |
| A row of records at a time into a strip in internal RAM, written once into the 720x480 packed 4:2:0 frame the LCD shows (display conversion included) | 93 ms |

The stream stage went from 167 to 122 ms per 1M words (about 26 ms a frame): the symbol table grows instead of a counting pass, HP zero bits are counted four slots at a time, and slots unpack straight from the words without a 3 MB buffer.

What didn't help: slot bits packed in words (codec slower by 8 ms a frame), the codec and its tables in internal RAM by a linker fragment (no change), a fast path for slot words in the parser (no change). A 128-byte L2 cache line crash-looped the firmware at boot; reflashed through the CH343.

Where the time goes: in cycles, the IDCT was about 1,400 a block and writing its output to PSRAM about 830 more, before the strips. Reading PSRAM through the cache runs about 12 cycles a 16-bit word (67 MB/s), a plain sum over 1M captured words taking 31 ms. Strips in LP SRAM, which `MALLOC_CAP_INTERNAL` alone can return, ran the codec at 530 ms a frame; `MALLOC_CAP_DMA` keeps them in HP memory.

## Verdict

Adopted. End to end about 120 ms a frame, 8 fps, from 700 ms. 60 fps (17 ms) needs about 7x more: the luma IDCT and coefficient unpacking on both cores are most of what's left.

## Next

- Luma IDCT in PIE SIMD, 8 columns a vector.
- A low-resolution preview from each record's DC terms, which skips the IDCT entirely.
- The analog decoder's 97 KB ring leaves the strips about 30 KB of internal RAM; a live HDZero mode would free it.
