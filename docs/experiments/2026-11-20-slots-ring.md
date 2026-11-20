# 2026-11-20: continuous slots capture for hdz live

## Question

Can the P4 receive the Nano's stage B slots stream without a break and parse it as it arrives, so `hdz live` loses no frames between grabs, and what does the parse cost?

## Setup

- Commit: this one
- Bitstream: hdz_top build 9, seed 3, loaded into the Nano's SRAM
- Boards: the pinned p4vrx P4, Nano and C5; no HDZero transmitter, so the bus carries what the Nano makes of noise
- Wiring changes from `../wiring.md`: none

## Method

- `iq_ring_start` runs PARLIO RX with partial receives into a 2M-word (4 MB) ring at the start of the PSRAM capture buffer, the DMA wrapping without end.
- `hz_stream` in `hdzrx/slots.c` parses words into a symbol history as they arrive; `hz_stream_frames` assembles the newest complete frame for the JPEG pipeline. On the Mac, `hdzdecode --ring N` feeds a capture through rings of 2^21 and 2^18 words in 63 KB pieces.
- `hdz live 3` prints the bus rate, the share of idle words in the last 4096 and the parse's share of a core each second.

## Results

- Counting the partial-receive callbacks gave 1.2M words/s: the driver reports one node per interrupt and misses nodes that finish together. Reading the DMA's position from `in_dscr_bf0` and staying two nodes behind gives 13.3M words/s, the bus rate, with nothing behind.
- `esp_cache_msync` with `UNALIGNED` and `M2C` hung the P4; invalidating whole 128-byte lines works.
- The Mac's frames through both rings match the linear parse byte for byte.
- Parse cost on noise, by step, at 13.3M words/s:

| Change | Parse, % of a core |
| --- | --- |
| word at a time | 63-64 |
| two words a load | 58 |
| L2 preload of the next 8192 words | 54-55 |
| loop state in locals (no strict aliasing in the build) | 42 |
| idle runs eight words a test | 35-50 |

- The last row varies with how much of the bus is idle: 35% at 99% idle, 49% at 79-92%. From internal RAM the same loop takes 8.8 ns a word; from PSRAM 44.8 ns without preload, about 27 ns with it. Without the preload the parse took 53% where it took 36% with it.
- Putting `hz_stream_feed` in IRAM changed nothing (50% both ways), so it stays in flash.
- Internal RAM left during live: 6.6 KB largest block, so the ring can't be internal.

## Verdict

Adopted. `hdz live` captures continuously at the bus rate. The parse is bound by PSRAM reads. With a real signal about 46% of the bus is idle, so expect it above the 49% measured here; not yet measured.

## Next

- Measure the parse and frame rate with an HDZero transmitter.
- If the parse crowds the re-coding, have the Nano gate the PCLK or drive a valid line during idle, so the DMA stores only slot and header words.
