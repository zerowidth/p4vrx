# HDZero at the event: capture and decode

How to collect HDZero I/Q with the p4vrx receiver and see what it decodes to, on the Mac, within a minute or so of a pilot powering up.

## The event build

Use `event-capture-2026-11-18b` (git tag; jj bookmark `event-capture-b`). The first tag, `event-capture-2026-11-18`, has a fault in its raw grabs: the 40 MHz bus doubled 0.4-1.2% of words, each a one-sample timing slip for HDZero ([the doubled words](experiments/2026-11-18-nano-link-doubles.md)). In the b build the Nano (`fm_top` build 6) flips alternate words and the P4 drops the doubles after every grab; its `ok grab` line says how many (`doubled=N`, typically 0.1-0.3%).

The boards were left on the b build: the P4 flashed, the Nano's flash holding `fm_top` 6 (`nano read 0 3` gives `50 56 06`), the C5 with its `11p` command. To put them back on it from another checkout:

```bash
jj workspace add ../p4vrx-event -r event-capture-2026-11-18b
```

Then, in `../p4vrx-event`:

```bash
rake p4:flash
```

```bash
rake c5:flash
```

```bash
TOP=fm_top rake fpga:build fpga:flash
```

Afterwards, `jj workspace forget p4vrx-event`. The P4 firmware needs `fm_top` 6 or later for clean raw grabs: with an older Nano image it skips the clean-up and the doubles stay in.

Fallback if raw grabs misbehave: the C5-clock path made the Nov 4 captures, but only with the old pass-through bitstream (`TOP=passthru_lockout_top`); with `fm_top` the lockout takes one C5 clock edge in three, so `iq start CH 2` then `iq N` gives 13.3 MS/s, too slow for HDZero.

## Before

- The Nano runs `fm_top` build 3 or later from its flash (`nano read 0 3` gives `50 56 03`), and `selftest` says ok.
- `hdz` prints `hdzero=0 score=1.1-1.4` on analog or an empty channel.
- The hdzero-captures checkout sits beside this repo (`../hdzero-captures`), or `HDZERO_CAPTURES` points at it.

## Capture

1. Tune the P4 to the HDZero pilot's channel (picker, or `decode on R8`).
2. Run the watcher on the Mac:

   ```bash
   uv run --with pyserial python tools/hdzwatch.py --decode
   ```

3. When the P4 sees HDZero it prints `event hdzero=1 score=… ch=…`. The watcher then grabs 4M samples (100 ms, about 6 frames) every 15 s, up to 4 per detection. Each grab pauses the analog decoder through its dump (about 35 s for 4M samples; `iq grab ... hold`, then `iq resume`), and the watcher checks the dump against the grab's CRC (`CRC ok` in its line, `crc_ok` in the `.json`).
4. Files land in `captures/hdz/` as `iq-CH-TIME.bin` and `.json`, in hdzero-captures' format. With `--decode`, each is decoded straight away into `iq-CH-TIME-frames/`.

The watcher grabs with the C5's narrow filter, analog's 802.11p setting, about ±6 MHz. At the event every narrow grab of a live pilot decoded and no wide one did ([the event captures](experiments/2026-11-18-event-captures.md)). `--filter wide` turns the filter off for the grab, and `--filter ab` alternates the two. Each capture's `.json` and `hdzdecode.py`'s line name the filter.

Without detection (a weak signal, or to grab regardless): `--now` takes one capture and exits. `--samples 8000000` takes 200 ms. To test the chain without a transmitter, `--fake 40` makes the P4 report HDZero for 40 s.

## Decode

```bash
uv run --with-requirements ../hdzero-captures/requirements.txt python tools/hdzdecode.py --both captures/hdz
```

`--both` runs hdzrx and our C port (`--c` the C port alone). The C port takes the whole capture, detects each frame's mode (720p60, 540p90, 1080p30, 960x720p60), and doesn't have hdzrx's float32 sync failure: on 191206's 200 ms it decodes 11 frames, all with special symbols, where hdzrx finds none. Its PNGs go to `-c/`. One line per capture and decoder: CP strength (HDZero reads 3-7x, analog and noise about 1), carrier offset, frames, how many had special symbols, and the concealed-record median. PNG frames and the full log are in each `-frames/` folder. On the 2026-11-04 captures: 191225 and 191250 decode with 11 frames and specials in each; 191237 partly; 191206 syncs but its bits don't decode (hdzrx's float32 running sum in cp_sync, see [the gap list](hdzero-gaps.md); the C decoder decodes it).

## Decode on the P4

- `hdz decode` grabs 1.4M samples (35 ms) and decodes one frame on the P4 in about 5 s, with the analog decoder paused, and holds the frame on the LCD until `hdz show off`. It prints `hdz frame {...}` and `ok hdz run frames=N cp=… cfo=…`.
- To check the P4 against hdzrx on what it just saw: `uv run --with pyserial --with-requirements ../hdzero-captures/requirements.txt python tools/hdzrun.py --grab`. It grabs, fetches the I/Q, runs it on the P4 with dumps, and prints the stage-by-stage compare and the first stage that differs.
- On a capture already on the Mac: `tools/hdzrun.py captures/hdz/iq-CH-TIME` uploads it and does the same. `decode on` reuses the capture buffer, so upload after tuning.

## What to look for

- CP over 3x but no special symbols: timing and CFO work, the bits don't. Compare with 191206.
- Concealed records in the thousands: noisy band edges. Compare narrow and wide captures of the same pilot; also try another gain (`decode gain N`, then `--now`).
- If wide wins: `hdz decode wide=1` on the P4.
- A clipped capture: the `.json`'s gain over about 65 on a strong signal.
