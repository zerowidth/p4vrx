# 2026-11-18: HDZero captures at the event

## Question

Does the p4vrx capture path (detector, raw 40 MS/s grab, watcher, Mac decode) work on live HDZero at an event, and which C5 filter gives decodable grabs?

## Setup

- Commit: voov (stage B stack and the UI commits), then kqny and llsy (touch and boot self-check retries) from 01:20 UTC on
- Bitstream: Nano `fm_top` build 6 from its flash
- Boards: the pinned p4vrx P4, C5 (802.11p filter command) and Nano; serials in `mise.local.toml`
- Wiring changes from `../wiring.md`: none

## Method

`tools/hdzwatch.py --decode --out ../hdzero-captures`, first on R4 (5769 MHz), then on R8 (5917 MHz) where a pilot flew HDZero 720p60. The first R8 grabs were 4M samples alternating narrow and wide filters (`--filter ab`); the rest 8M samples, narrow only. Each capture was decoded by hdzrx and the C port (`tools/hdzdecode.py --both`). A frame counts as good when the C port reads it as 720p60 with all three special symbols.

## Results

- R4: 9 captures, none HDZero. CP strength 1.02-1.04, no frames. The spectrum is peaky within ±7 MHz with discrete tones, not the flat ±5 MHz plateau of 191225: analog. The P4's detector scored 1.9-5.1 on them, against 1.1-1.4 for analog before: false positives.
- R8, filter: narrow 5 of 5 grabs decode (CP 2.2-3.6, CFO about 39 kHz, all frames with specials); wide 0 of 4 (CP 1.03-1.42).
- R8, all: 43 captures, CRC ok on all, gain 50-77; 25 decode, 152 good 720p frames of 196; 195448, 195527 and 200522 decode all 11 frames. 18 sync too weakly for any frame. Good frames conceal 140-4,000 records.
- The C port's other 44 frames are its own fault: when a special symbol is missed it joins two frames, calls them 1080p30 or misplaces the start, and decodes noise. Nobody flew 1080p.
- Doubled words dropped by the P4: 0.08-0.42% on narrow grabs, 0.07-0.67% on wide, 0.02-0.18% on R4's analog.
- On power-up the GT911 and the self-check failed: the P4 probed before the panel, Nano and C5 were ready. Both now retry (kqny, llsy).
- Data: `../hdzero-captures/iq-R4-20261118-*` and `iq-R8-20261118-*`, 2.1 GB with the older captures.

## Verdict

Adopted: narrow filter for HDZero grabs. The capture path works on live HDZero; the wide filter, which the [filter test](2026-11-18-c5-wide-filter.md) expected to help, loses sync altogether.

## Next

- The C port: frames whose start is misplaced (26 left with 0-2 or 4 specials). The joined frames are fixed: a 720p60-length training run a 1080p30 length before the next now decodes as 720p60, which lifts the R8 set from 152 to 170 good frames of 196; the 2026-11-04 captures decode as before (191206, 191225 11 frames, 191250 10, all good).
- The detector's false positives on analog, from the R4 set.
- Gain: the AGC swung 50-77 between grabs on one pilot.
