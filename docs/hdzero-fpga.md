# HDZero PHY in the Nano

Move the HDZero receiver's PHY from the P4 (`hdzrx/`, the C port of hdzrx) into the Nano, model first, each block bit for bit with its model in simulation. Stage A puts the front end in the Nano and sends per-symbol spectra to the P4; stage B adds equalise, demap and descramble so slots go out instead.

Status, 2026-11-18: stage A modelled (`models/hdz_front.py`) and in RTL (`fpga/rtl/hdz_front.v`, `hdz_fft.v`, `hdz_r22.v`), bit for bit with the model in iverilog (`models/hdz_front_check.py`, `models/hdz_fft_check.py`); `hdz_top` (build 7) is the HDZero image: `fm_top` with the front end in place of FM demod and CVBS sync, which don't fit beside it (50% LUT4, 26% ALU, 58% block RAM, 24 of 48 MULT18; the 40 MHz domain closes at 53.6 MHz). On hardware its stream is well formed in simulation and in structure, but the 40 MHz bus doubles words often enough with spectra that only about 1 symbol in 9 arrives the right length ([the doubled words](experiments/2026-11-18-nano-link-doubles.md)); stage B's slots fit a 13.33 MHz bus, which would end that. The C receiver decodes its stream on the Mac and the P4 (`hz_receive_symbols`; `hdz decode src=nano`). Stage B prototyped in C.

## Stage A: front end

All on the 40 MHz clock, one 40 MS/s I/Q sample a clock from the raw lanes; 27 MS/s parts run on a clock enable.

1. DC: each sample less the mean of the 2,048 around it, as hdzrx's local mean; a 1,024-sample delay makes it causal. 9-bit out.
2. Resample 40 to 27 MS/s: a polyphase FIR of 8 taps and 27 phases (output m from inputs around 40m/27, phase (40m) mod 27), 9-bit coefficients, each phase summing to 256. Kaiser-windowed sinc, cutoff 12.5 MHz. 16 MULT9.
3. CP timing: y[n-1024] conj(y[n]) on 8-bit samples, summed over 32, magnitude as max + min/2, folded over 1,056 positions for 64 symbols (2.5 ms). The peak sets the symbol start. Corrections of 16 samples or less move the next symbol's window; larger ones resync.
4. Fractional CFO: the block after a peak sums the correlation at the peak, a CORDIC gives its angle in 2^-16 turns, and the NCO steps that over 1,024 samples. Whole bins are left to the receiver, as an index shift.
5. NCO: a 32-bit phase accumulator through a 1,024-entry, 12-bit sin/cos table.
6. FFT: 1,024 points, radix-2² decimation in frequency (the R2²SDF's arithmetic), 18-bit, each of the ten butterflies halving, Q15 twiddles with rounding. The window starts 8 samples into the CP. Bins come out bit-reversed.
7. Output scaling: bin k times G[k] A >> 13, G a per-bin gain table (Q4, `fpga/rtl/hdz_gain_c5narrow.hex`, measured through the C5's 802.11p filter, up to 8×) that lifts the band edges before quantising, A an AGC (Q5) that brings the mean |v| to 14 over each 64 symbols. Saturated to ±63.

### Bus format

16-bit words on the raw I/Q bus (PCLK 40 MHz), each lane value v a 7-bit byte read as 2v+1 by the P4, as raw I/Q. A bin never takes v = -64, so:

- (-64, -64) starts a symbol. Then three header words, each 14 bits as two 7-bit values (I bits 0-6, Q bits 7-13): {cfo_valid, resync, symbol count (12 bits)}; the window's offset in samples from where it would be without timing corrections since the last resync (signed), whose phase ramp across the bins the receiver turns back out; the AGC's A, which the receiver divides back out.
- Then 1,024 bins in bit-reversed order.
- (-64, 0) is idle.

1,028 words a symbol at 25.6k symbols a second is 26.3M words a second, 66% of the bus.

## Results of the model

The C receiver on the model's stream against it on the samples (float front end), first 4M samples of each Nov 4 capture, decision error (median squared distance to the nearest 16-QAM point) on bins |k| < 300 and 300-444:

| Capture | Float front end | Model front end |
| --- | --- | --- |
| 191225 | -20.0 to -20.4 dB, -15.7 to -17.5 dB (one frame -17.5/-13.5) | -19.0 to -19.8 dB, -14.3 to -16.0 dB (one frame -15.9/-12.1) |
| 191250 | -15.7 to -18.2 dB, -11.1 to -14.0 dB | -15.6 to -17.8 dB, -11.0 to -13.8 dB |

- Every frame of 191206, 191225 and 191250 finds its three special symbols. 191237 is weak in both (hdzrx finds 0-2 specials a frame there).
- The fixed-point FFT is within 0.13% of a float FFT; swapping in a float FFT or scipy's resampler changes nothing measurable, and moving the window (8, 4, 0, -4 samples back) shows 8 is best. The remaining 0.2-1 dB is in the timing and CFO tracking or the 7-bit output, not found yet.
- Without the gain table, the outer bins lost 4-6 dB to quantisation (their level is 15-20 dB down). Without the AGC, a fixed scale clipped 28-53% of bins on the louder captures.
- A timing correction of one sample is a full turn of phase ramp across the band, which broke the training runs (one run lost, read as 1080p30) until the header carried the offset for the receiver to undo.
- Slots agree with the float decode on 80-95% of non-noisy slots per frame; agreement says which differ, decision error says which is better.

## Resources, estimated

| Block | MULT9 | MULT18 | Block RAM |
| --- | --- | --- | --- |
| DC | | | 1 |
| Resample | 16 | | 1 (coefficients) |
| CP correlator, fold | 4 | | 3 |
| NCO | | 4 | 2 |
| FFT | | 12-16 | 7 (delays 512, 256, 128; twiddles) |
| Output scale, AGC | 1 | 2 | 1 (gain table) |

About 16.5 DSP macros with `fm_top`'s 6.5 makes 23 of 24, which is tight; synthesis will tell. The FFT can use the three-multiplier complex product.

## Stage B: equalise, demap, descramble

hdzrx's back end looks at the whole frame before deciding a bit: the scattered-pilot offset by the boost over all 409 data symbols, and a per-bin trim from the 4th power of all of them. A streaming receiver can't hold the frame, so stage B was tried causally in the C receiver first (`hdzrx_host --causal 1|2`), the first frame bootstrapped as now:

- The pilot offset steps by 8 every symbol, training and X included, so once known it is predicted from the symbol count since the last frame.
- `--causal 1`: each frame takes the previous frame's trim and noisy bins.
- `--causal 2`: no trim; a per-bin tracker, one complex tap a bin, normalised LMS (mu 0.05) on 16-QAM decisions, symbol by symbol, its taps carried from frame to frame. The 0/90 degree choice comes from the training symbols, which arrive before the data; the 0/180 one is an inversion of HP bits that can be flagged at the frame's end and applied by the P4.

On 200 ms of 191206, 191225 and 191250 (11 frames each), decision error on |k| < 300, and the share of slots that agree with the batch decode on bins neither flags as noisy:

| | Batch (hdzrx) | Previous frame's trim | Per-bin LMS |
| --- | --- | --- | --- |
| 191206 | -16.4 to -20.2 dB | -14.6 to -19.5 dB | -16.4 to -21.4 dB |
| 191225 | -17.4 to -20.3 dB | -15.9 to -19.6 dB | -17.4 to -21.6 dB |
| 191250 | -14.9 to -17.2 dB | -14.5 to -17.2 dB | -14.8 to -17.2 dB |
| Agreement with batch, 191225 | | 74-97% | 88-96% |

The tracker's decision error is optimistic (it adapts toward its own decisions), but its slots also agree with the batch decode better than the previous frame's trim does. It is the plan for stage B: per bin a tap (1,024 complex words, one block RAM), per data bin a decision, an error and an update, which is one complex multiply-accumulate a bin at the symbol rate. The outer bins (300-444) on 191250 lose about 1 dB against batch, and the noisy-bin flags from the previous frame conceal more records; both are open.

### Stage B streamed, symbol by symbol

`hdzrx_host --words W --stream N` runs stage B as the Nano would: one symbol at a time, nothing from later symbols. It finds training runs by the coherence of neighbouring symbols (over 0.6, 10 or more), builds the channel from each run's symbols turned onto one phase (the run's first symbol left out, as hdzrx does), equalises with the pilots, tracks each bin with the LMS, takes the scattered-pilot offset from the first frame and predicts it after, and puts out every non-training symbol's slots; frames are assembled the way the P4 would (data after a run, X two before the next), with the 0/180 degree choice from the HP bits. The first frame only seeds the offset and the tracker.

Slots agreeing with the batch decode, frame by frame, on the model's spectra of the first 4M samples:

| | 191225 | 191206 | 191250 |
| --- | --- | --- | --- |
| Streamed (`--stream 1`) | 96, 95, 81% | 90, 84, 95, 96% | 83, 80, 80, 79% |
| Sign walk down only, one pass (`3`) | 90, 95, 75% | 90, 84, 95, 96% | |
| One phase line and one gain a symbol (`5`) | 89, 76, 9% | 77, 7, 7, 13% | |
| LMS without normalising (`9`) | 90, 90, 64% | 86, 63, 72, 73% | |

So for the RTL: the one-direction walk (it lets a single descending pass build H, equalise and demap), but hdzrx's pilot interpolation of gain and phase across bins and the normalised LMS, both with reciprocals from lookup tables. The streamed picture is clean apart from the speckle that concealment would hide.

### Stage B in integers

`models/hdz_stageb.py` is stage B as the RTL will run it, in integers, on the front end's FFT output: 12-bit bins (times G[k] A >> 9), the whole-bin shift as a register (-1 for the C5), the timing ramp undone from the header offset, coherence in 12-bit-shifted sums, the run's phase by CORDIC, the sign walk by the sign of Re(Z conj(previous)), 1/H and the pilot gain by a 256-entry reciprocal table on a 9-bit mantissa, the pilot phase line by fixed sums over the known pilot positions, decisions in Q11 (A = 916), LMS taps in Q14 with mu 1/16.

On the first 4M samples of each capture, every frame finds its three special symbols, and slots agree with the batch decode about as well as the float stream does:

| | Float stream | Integer model |
| --- | --- | --- |
| 191225 | 96, 95, 81% | 90, 94, 78, 93% |
| 191206 | 90, 84, 95, 96% | 89, 81, 94, 94% |
| 191250 | 83, 80, 80, 79% | 80, 76, 78, 71% |

It is the reference for the stage B RTL, block by block.

### Stage B in RTL

`fpga/rtl/hdz_sb_in.v` takes the front end's bins into two symbol buffers and sums the coherence as they arrive. `fpga/rtl/hdz_sb_pass.v` then does the rest per symbol, on the 40 MHz clock:

- The training decision.
- For a training symbol, the run's phase by CORDIC (`hdz_cordic.v`) and Z accumulated over the bins.
- For any other symbol once H exists, a prelude and one descending pass:
  - The prelude takes e1 at the 24 pilots through four CORDICs and fits the phase line.
  - The pass covers bins 444 to -444, one a clock. It walks H when a run has just ended, then makes 1/H, equalises, tracks and demaps.
- Reciprocals come from `hdz_recip.v`'s table, and constants from `hdz_sb.vh` (both written by `hdz_stageb.py --tables`).

Slots go out during the pass, and the symbol's flags (training, data, frame start, special, pilot offset) after it.

`models/hdz_sb_check.py` runs both blocks in iverilog, with bins arriving at 27/40 of the clock in 1,564-clock symbols. Every symbol's flags and slots are bit for bit with the model:

- 191225: 1,400 symbols, 592 of them with slots.
- 191206: 1,500 symbols, 973 with slots.
- 191250: 1,500 symbols, 709 with slots.

The pass is busy for at most 1,163 clocks a symbol.

Two changes to the model came with that RTL:

- Z, E, z and the taps saturate at 24 bits. Nothing in the three captures reaches that.
- Tracking starts on the symbol after the boosts settle the pilot offset, not on that same symbol, since the RTL knows the verdict only after its pass. This changes 0.1% of slots in later frames, through the taps.

### Fitting stage B

Synthesised on its own, the first RTL took 108 MULT18 and 18 MULT36, against about 11 MULT18-equivalents the front end leaves (24 MULT18 and 25 MULT9 used of 48), and about 15k LUT4 with ALUs, against about 10k left. The model now holds every value to a width that lets each product fit one 18x18 multiplier, and drops what costs most for least:

- Z saturates at 18 bits, e1 at 16, E at 17 (symmetric, ±65,535), z at 16 and the taps at 18.
- 1/H is per bin: H shifted so its larger part has 15 bits, the reciprocal of that, and the shift. With no global shift, 1/H is built during each training symbol from that symbol's Z, into a spare bank.
- The coherence sums are shifted together under 2^17 before the test, and the run's phase CORDIC takes the sum shifted under 2^15.
- The pilots correct each bin by their complex inverse, 2^22 / (e1 v), interpolated between pilots, in place of hdzrx's phase line, residual and gain. That removes the per-pilot CORDIC, the phase table read and the gain reciprocal, and three of the products a bin.
- The LMS step is e u >> 14, with u = 2^24 conj(E) / |E|^2 from the reciprocal table, the same path as the pilots' inverse.

Slots agree with a batch decode of the same 4M samples:

| | Line, residual, gain | Now |
| --- | --- | --- |
| 191225 | 89.1, 94.0, 80.6, 91.6% | 89.3, 93.6, 78.8, 91.6% |
| 191206 | 85.7, 82.4, 92.7, 93.8% | 85.4, 80.9, 92.5, 93.6% |
| 191250 | 81.9, 77.8, 79.3, 72.0% | 82.0, 77.6, 79.2, 72.1% |

Decision error with complex interpolation, before the LMS step change, against the phase line: 191225 -19.24 against -19.29 dB on |k| < 300 and -12.90 against -13.05 dB on the outer bins; 191206 -17.92 against -18.13 dB and -10.13 against -10.87 dB.

The RTL takes a bin every two clocks: each multiplier serves two stages, one in each clock, nine in the pass and five in the input block, and two more for the once-a-symbol products. Per symbol it is busy for at most 2,081 clocks, which fits a 60 MHz clock (2,346 a symbol) or anything faster. Synthesised on its own (yosys, before place and route): 5.6k LUT, 1k MUX2, 2.5k ALU, 5.6k flip-flops, 19 MULT18, 18 block RAM halves and 90 RAM16. `models/hdz_sb_check.py` holds it bit for bit with the model: 1,400 symbols of 191225 and 1,500 each of 191206 and 191250.

### Stage B in the HDZero image

`hdz_top` (build 9) runs stage B (`fpga/rtl/hdz_sb.v`) and drops the CP detector and the 40 MHz spectra bus to make room.

- The front end gives stage B its bins on `clk40`: each bin times G[k] A >> 9 to 12 bits, in the FFT's order, with the symbol's window offset mod 1024 and its resync flag (`hdz_front.v`'s `sb_*` port, bit for bit with the model: `models/hdz_front_check.py`).
- Stage B runs on 67.5 MHz, the free CLKOUTD of the 27 MHz PLL, so a symbol is 2,640 of its clocks against at most 2,038 busy. Async FIFOs carry the bins in and the bus words out.
- On the bus, register 0x2a bit 0 puts stage B's words out with FM's timing (PCLK 13.33 MHz), a word each PCLK, idle (0) when there's none:

| D13..D12 | D11..D0 |
| --- | --- |
| 01 | in pairs: six slots' HP bit pairs (b0 b1), then their LP pairs (b2 b3), the first slot in D11..D10 |
| 10 | the symbol's count, after its slots |
| 11 | training, data, frame start, special, the pilot offset (5 bits), slots in the last pair (3 bits: 0 none, 1-5, 6 full) |
| 00 | idle |

The P4 appends each symbol's pairs to two bit planes, HP and LP, so a block's bits (its HP pairs, then its LP pairs, section 7.4's order) are two runs it copies with shifts, rather than a de-interleave a slot at a time (build 8 sent three whole slots a word; [the de-interleave note](experiments/2026-11-19-fpga-deinterleave.md)).

About 280 words a data symbol, 7.2M words a second, half the bus.

- 0x2b bit 0 is set (sticky) if a symbol arrived while stage B was still on the last; 0x2c-0x2d count the symbols it has worked.
- 0x2e is the whole-bin carrier offset stage B reads its bins at, signed, -1 at power-up. The 2026-11-04 VTX sat at -1, the event's at +1 ([the event captures](experiments/2026-11-18-event-captures.md)); at the wrong offset no frame decodes.
- `hdzrx/slots.c` (`hz_receive_slots`) assembles frames from the words as the model's `assemble()` does, as the two planes, and decodes them, on the Mac (`hdzrx_host --slots FILE`) and the P4 (`iq grab N slots`, `hdz decode src=slots`; build 9 or later).
- Build 9 sits at nextpnr's edge (74% LUT4): of seeds 2-6 only 3 places and meets timing, which `hdz_top.seed` pins.

`models/hdz_sb_check.py --top` runs `hdz_sb.v` with its clock crossings and bus words in iverilog: 900 symbols of 191225 bit for bit (`--kshift=N` for another offset), and the C receiver on its words gives frame 0 slot for slot as the model's, which decodes to the picture (with the speckle of the bins batch decoding would conceal).

Fitting it took four changes beyond stage B's own: the FFT's twiddles on three products, the CP detector's 8x9 products on MULT9, stage B's re/im shifter pairs shared across the beat, and the resampler at 4 taps (0.1-0.4 dB of decision error). nextpnr places a GW2AR-18 DSP mix only when 2 x MULT18 + MULT9 <= 88 (synthetic designs: 36 + 16 places, 37 + 16 and 36 + 17 don't), and its "utilisation limit" error at 76-78% LUT4 was as often the DSP as the logic. Build 8: 74% LUT4, 38% ALU, 42 of 46 BSRAMs, 34 MULT18 and 10 MULT9; clk_sb 74.8 MHz against 67.5 (`hdz_top.sdc`), clk40 60.1 against 40.

On the Nano from SRAM, build 8 passes the P4's self-check, stage B keeps up with every symbol (its counter runs, no overrun), and `iq grab 400000 slots` then `hdz run src=slots` parses 760 symbols from the 30 ms of words. Without an HDZero signal it decodes no frame; that waits for one on air.
