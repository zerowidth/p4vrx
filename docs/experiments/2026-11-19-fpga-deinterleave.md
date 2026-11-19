# 2026-11-19: The slot bits de-interleaved in the Nano

## Question

The design review's option C: if stage B sends the slot bits so the P4 needn't de-interleave each block's HP and LP pairs a slot at a time, how much of the P4's term unpacking goes, and does the image still fit?

## Setup

- Commits: nwow (stage B's packer, the P4's planes), rsxu (the seed)
- Bitstream: `hdz_top` build 9, synthesised and placed only; not yet on the Nano (the boards were unplugged)
- Boards: the pinned p4vrx P4, before it was unplugged
- Wiring changes from `../wiring.md`: none

## Method

Stage B's packer sends six slots' HP pairs (b0 b1) in a word and then their LP pairs (b2 b3), the first slot on top; the header's spare bit makes the last pair's count 3 bits. The model check (`models/hdz_sb_check.py --top`) parses the new words. The P4 and Mac receivers append each symbol's pairs to an HP and an LP plane; the codec and the JPEG writer copy a block's 2n HP bits and then its 2n LP bits from them (`hz_slots_t` takes the planes or one byte a slot, as raw captures still give). On the P4, simulated words for 195448 at +1 bin uploaded, `hdz run src=slots bench=1` and `loop=5 jpeg=2`. nextpnr on build 9 with seeds 2-6.

## Results

- The top bench bit for bit: 900 symbols of 191225, 2,000 of 195448 at +1 bin. Frames from the new words byte for byte as the old format's, planes and strips; raw-capture frames unchanged.
- P4, cycles a record: block bits 1,327 to 567, terms 5,012 to 4,363, 4x4 6,781 to 6,062, 8x8 9,373 to 8,383. The stream stage from about 120 to 110 ms per 1M words. The JPEG pipeline 13.8 to 15.2 fps.
- Build 9: 74% LUT4 (15,483), 42/46 BSRAM, 34 MULT18 + 10 MULT9. Seed 3 places and routes, clk_sb 72.0 MHz (67.6 needed), clk40 56.4; seeds 2 and 4 don't place, 5 and 6 miss clk_sb at 64-65 MHz.

## Verdict

Adopted. The de-interleave was a quarter of the term unpacking's estimate and gave about 13%: what's left is the field parsing itself. Build 9 fits only by seed, so the next RTL change needs room made first.

## Next

- Build 9 on the Nano: `iq grab N slots`, `hdz run src=slots`, `hdz live`.
- Room on the Nano, so builds place with most seeds.
