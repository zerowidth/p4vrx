"""Fixed-point model of the Nano's HDZero stage B: the front end's per-symbol spectra in, descrambled slots out, one
symbol at a time (docs/hdzero-fpga.md). The float version is `hdzrx_host --stream 3` with the normalised LMS; this
is the same in integers, written for the RTL.

Per symbol, in one pass over the bins from +444 down:
1. In: the FFT's bins times G[k] A >> 9 (the front end's per-bin gain and AGC), 12 bits, at natural index bin + k_shift
   (the whole-bin CFO, a register: -1 for the C5), turned by exp(-j 2 pi bin off / 1024) to undo the window's timing
   corrections.
2. Training: neighbouring symbols coherent over the active bins (|sum X conj P|^2 > 0.36 |X|^2 |P|^2), 10 or more in a
   row; each run symbol after the first turned onto one phase (CORDIC of the coherence sum) and summed into Z.
3. At a run's end H comes from Z by the sign walk, descending (the sign that keeps Re(H conj(previous)) >= 0, pilots
   by their known values), and 1/H from a reciprocal table, after scaling H to 15 bits.
4. Data: X / H, then by the pilots: phase as a line plus the residual interpolated between pilots, gain interpolated,
   divided out with the reciprocal table; then the per-bin normalised LMS (mu 1/16), decisions on 16-QAM in Q11.
5. Slots: record bins (not the pilots of this symbol's offset) from +443 down, descrambled; a special-symbol count.
   The scattered-pilot offset comes from the first frame's boosts and is predicted after.

    uv run --with numpy python models/hdz_stageb.py CAPTURE_PREFIX [samples]
    uv run --with numpy python models/hdz_stageb.py --tables [fpga/rtl]
"""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hdz_front as F  # noqa: E402

N = 1024
CONT = np.array([-444, -400, -360, -312, -280, -240, -224, -200, -168, -136, -96, -56,
                 56, 104, 128, 160, 184, 216, 264, 280, 312, 364, 404, 444])
CONT_VALUE = np.array([-1, 1, -1, -1, -1, 1, 1, 1, 1, 1, -1, -1, -1, 1, 1, 1, 1, -1, 1, 1, -1, -1, -1, 1])
B = np.arange(N) - 512
ACTIVE = (np.abs(B) <= 444) & ~((B >= -7) & (B <= 3))
IS_CONT = np.isin(B, CONT)
RECORD_OK = ACTIVE & ~((B >= -11) & (B <= 3)) & ~IS_CONT & (np.abs(B) <= 443)
K_SHIFT = -1
RUN_MIN = 10
UNIT = 2048                     # 16-QAM at unit mean power is +-1 and +-3 over sqrt(10)... levels A, 2A below
A = round(UNIT / np.sqrt(5))    # 916
MU_SHIFT = 4


def sat(v, bits):
    """Saturate to a signed register of `bits` bits, as the RTL does: each product then fits one 18x18 multiplier."""
    return np.clip(v, -(1 << (bits - 1)), (1 << (bits - 1)) - 1)


def lfsr(first32, n, invert):
    s = [int(c) for c in first32]
    while len(s) < n:
        r = len(s)
        s.append(s[r - 18] ^ s[r - 25] ^ s[r - 29] ^ s[r - 32])
    s = np.array(s, np.int64)
    return 1 - s if invert else s


SCR_HP = lfsr("11101000110010011010010100011011", 2 * 824, False)
SCR_LP = lfsr("01000100100010110001110011101010", 2 * 824, True)
LUT_C, LUT_S = F.lut()          # 2047 cos, sin of 2 pi k / 1024
RECIP = np.array([0] * 256 + [round((1 << 17) / m) for m in range(256, 512)], np.int64)


def rot(xr, xi, idx):
    """x exp(j 2 pi idx / 1024), Q11 table, rounded."""
    c, s = LUT_C[idx & 1023], LUT_S[idx & 1023]
    return (xr * c - xi * s + 1024) >> 11, (xr * s + xi * c + 1024) >> 11


def bitlen(m):
    """Bits in each positive integer (a leading-zero count in the RTL)."""
    return np.frexp(np.asarray(m, np.int64).astype(float))[1].astype(np.int64)


def times_recip(v, m):
    """v * 2^28 / m: m's top 9 bits (256..511) index a table of 2^17 / mantissa, the rest is a shift."""
    m = np.maximum(np.asarray(m, np.int64), 1)
    bl = bitlen(m)
    mm = np.where(bl >= 9, m >> np.maximum(bl - 9, 0), m << np.maximum(9 - bl, 0))
    p = np.asarray(v, np.int64) * RECIP[mm]
    sh = bl - 20
    r = np.where(sh >= 0, p >> np.maximum(sh, 0), p << np.maximum(-sh, 0))
    # the RTL's result is 56 bits: wrap as it does
    return ((r + (1 << 55)) & ((1 << 56) - 1)) - (1 << 55)


ATAN = [int(round(np.arctan(2.0 ** -k) / (2 * np.pi) * (1 << 16))) for k in range(14)]


def cordic(x, y):
    """Vectoring CORDIC as the front end's: the angle in 2^-16 turns and the magnitude times 1.6468 (gain), the
    input first shifted under 2^23 and the magnitude shifted back."""
    x, y = int(x), int(y)
    sh = 0
    while max(abs(x), abs(y)) >= (1 << 23):
        x, y, sh = x >> 1, y >> 1, sh + 1
    z = 0
    if x < 0:
        x, y, z = -x, -y, 1 << 15
    for k in range(14):
        if y >= 0:
            x, y, z = x + (y >> k), y - (x >> k), z + ATAN[k]
        else:
            x, y, z = x - (y >> k), y + (x >> k), z - ATAN[k]
    return z & 0xFFFF, x << sh


# pilot positions: they sum to 0 and their squares to 1,744,064, so the line fit is two constant multiplies
SUM_X2 = int(np.sum(CONT * CONT))
SLOPE_K = round((1 << 36) / SUM_X2)          # slope in 2^-32 turns a bin = (sum x ph) * SLOPE_K >> 20
MEAN_K = round((1 << 16) / len(CONT))         # mean = sum * MEAN_K >> 16
GAP_K = {g: round((1 << 16) / g) for g in np.unique(np.diff(CONT)).tolist()}
CORDIC_GAIN_Q11 = round(2048 * 1.646760258)   # 2^11 times the CORDIC's gain: the pilots come out at 2048


def stage_b(fr, fi, gain_out, agcs, offs, starts, nd=409, verbose=False, trace=None):
    """Per-symbol slots and flags from the front end's FFT output. Returns a list of dicts, one a symbol."""
    nsym = len(fr)
    out = []
    P = None
    run, phi = 0, 0
    Zr = Zi = None
    H = None
    invr = invi = None
    wr = np.full(N, 1 << 14, np.int64)       # LMS taps, Q14
    wi = np.zeros(N, np.int64)
    frame_b, o0, o0_b = -1, -1, -1
    score = np.zeros(4, np.int64)
    for t in range(nsym):
        p = gain_out * agcs[t]
        vr = np.clip((fr[t] * p) >> 9, -2048, 2047)
        vi = np.clip((fi[t] * p) >> 9, -2048, 2047)
        nat_r = np.zeros(N, np.int64)
        nat_i = np.zeros(N, np.int64)
        order = F.bin_order()
        nat_r[order], nat_i[order] = vr, vi
        n = (B + K_SHIFT) % N                 # natural FFT index of each bin
        xr, xi = rot(nat_r[n], nat_i[n], (-n * offs[t]) % N)
        if starts[t][2]:                      # resync: start over
            run, P = 0, None
        hi = False
        if P is not None:
            pr, pi = P
            nr = int(np.sum((xr * pr + xi * pi)[ACTIVE]))
            ni = int(np.sum((xi * pr - xr * pi)[ACTIVE]))
            ex = int(np.sum((xr * xr + xi * xi)[ACTIVE]))
            ep = int(np.sum((pr * pr + pi * pi)[ACTIVE]))
            hi = coherent(nr, ni, ex, ep)
            if trace is not None:
                trace.setdefault("coh", {})[t] = (nr, ni, ex, ep)
        if trace is not None:
            trace.setdefault("hi", {})[t] = hi
        if trace is not None:
            trace.setdefault("x", {})[t] = (xr.copy(), xi.copy())
            trace.setdefault("vin", {})[t] = (vr.copy(), vi.copy())
        flags = {"t": t, "train": hi, "data": False, "frame_start": False, "special": 0, "slots": None}
        if hi:
            if run == 0:
                Zr, Zi, phi = np.zeros(N, np.int64), np.zeros(N, np.int64), 0
                if out:
                    out[-1]["train"] = True
            phi = (phi + cordic(nr, ni)[0]) & 0xFFFF
            rr, ri = rot(xr, xi, -(phi >> 6))
            Zr, Zi = sat(Zr + rr, 18), sat(Zi + ri, 18)
            run += 1
        else:
            if run >= RUN_MIN:
                H = walk(Zr, Zi)
                invr, invi, inve = inverse(*H)
                if o0 >= 0:
                    o0 = (o0 - 8 * (t - o0_b)) % 32
                    o0_b = t
                frame_b = t
                flags["frame_start"] = True
            run = 0
            if H is not None:
                j = t - frame_b
                tracking = o0 >= 0            # the RTL knows the boosts' verdict only after the pass
                er, ei = equalise(xr, xi, invr, invi, inve)
                if o0 < 0 and 0 <= j < nd:
                    score += boost(er, ei, j)
                    if j == nd - 1:
                        o0, o0_b = 4 + 8 * int(np.argmax(score)), frame_b
                if tracking:
                    off = (o0 - 8 * (t - o0_b)) % 32
                    zr, zi = track(er, ei, wr, wi, off)
                    slots, special = demap(zr, zi, off)
                    flags.update(data=True, slots=slots, special=special, offset=off)
        out.append(flags)
        P = (xr, xi)
    return out


def walk(Zr, Zi):
    """The sign walk from +444 down: pilots by their values, others the sign keeping Re(H conj(prev)) >= 0."""
    Hr, Hi = np.ones(N, np.int64), np.zeros(N, np.int64)
    pr = pi = None
    for i in range(512 + 444, 512 - 445, -1):
        if not ACTIVE[i]:
            continue
        zr, zi = int(Zr[i]), int(Zi[i])
        b = i - 512
        if IS_CONT[i]:
            v = int(CONT_VALUE[np.flatnonzero(CONT == b)[0]])
            zr, zi = zr * v, zi * v
        elif pr is not None and zr * pr + zi * pi < 0:
            zr, zi = -zr, -zi
        Hr[i], Hi[i] = zr, zi
        pr, pi = zr, zi
    return Hr, Hi


def coherent(nr, ni, ex, ep):
    """|sum X conj P|^2 > 0.36 |X|^2 |P|^2, after >> 12 and a common shift that brings all four under 2^17."""
    a, b, ce, cp = nr >> 12, ni >> 12, ex >> 12, ep >> 12
    s = max(0, max(abs(a), abs(b), ce, cp).bit_length() - 17)
    a, b, ce, cp = a >> s, b >> s, ce >> s, cp >> s
    return (a * a + b * b) * 64 > 23 * ce * cp


def inverse(Hr, Hi):
    """1/H per bin as a mantissa and an exponent: H shifted so its larger part has 15 bits, then the table
    reciprocal; 1/H = (invr + j invi) 2^(e - 28)."""
    big = np.maximum(np.maximum(np.abs(Hr), np.abs(Hi)), 1)
    e = bitlen(big) - 15
    hr = np.where(e >= 0, Hr >> np.maximum(e, 0), Hr << np.maximum(-e, 0))
    hi = np.where(e >= 0, Hi >> np.maximum(e, 0), Hi << np.maximum(-e, 0))
    m = hr * hr + hi * hi
    return times_recip(hr, m), times_recip(-hi, m), e


def equalise(xr, xi, invr, invi, inve):
    """X / H, then the pilots' phase (line plus interpolated residual) and gain (interpolated) divided out; Q11."""
    e1r = sat((xr * invr - xi * invi) >> (15 + inve), 16)
    e1i = sat((xr * invi + xi * invr) >> (15 + inve), 16)
    idx = CONT + 512
    pr, pi = e1r[idx] * CONT_VALUE, e1i[idx] * CONT_VALUE
    cv = [cordic(a, b) for a, b in zip(pr, pi)]
    ph = np.array([c[0] for c in cv], np.int64)                    # 2^-16 turns
    amp = np.array([c[1] for c in cv], np.int64)                   # |r| times the CORDIC gain
    ph = np.where(ph >= 32768, ph - 65536, ph)
    ph = np.concatenate([[ph[0]], ph[0] + np.cumsum(((np.diff(ph) + 32768) % 65536) - 32768)])   # unwrap
    x = CONT
    slope = (int(np.sum(x * ph)) * SLOPE_K) >> 20                   # 2^-32 turns a bin
    inter = (int(np.sum(ph)) * MEAN_K) >> 16                        # the pilots' x sum to 0
    res = ph - (inter + ((slope * x) >> 16))
    theta = inter + ((slope * B) >> 16) + interp(B, x, res)
    a_k = np.maximum(interp(B, x, amp), 1)
    # turn by -theta, scale by 2^11 x gain / a_k: the pilots come to 2048
    rr, ri = rot(e1r, e1i, -(theta >> 6))
    g = np.minimum(times_recip(np.full(N, CORDIC_GAIN_Q11, np.int64), a_k) >> 17, (1 << 17) - 1)
    return sat((rr * g) >> 11, 17), sat((ri * g) >> 11, 17)


def interp(k, xp, fp):
    """np.interp on integers: clamped at the ends, linear between, rounded down."""
    out = np.empty(len(k), np.int64)
    for n, kk in enumerate(k):
        if kk <= xp[0]:
            out[n] = fp[0]
        elif kk >= xp[-1]:
            out[n] = fp[-1]
        else:
            p = np.searchsorted(xp, kk) - 1
            out[n] = fp[p] + (((fp[p + 1] - fp[p]) * (kk - xp[p]) * GAP_K[int(xp[p + 1] - xp[p])]) >> 16)
    return out


def boost(er, ei, j):
    """The first frame's scattered-pilot class boosts, as hdzrx's scattered_offset_d0, with |re| + |im|."""
    mag = np.abs(er) + np.abs(ei)
    cm = np.array([(int(mag[BOOST_SEL[c]].sum()) * BOOST_K[c]) >> 16 for c in range(4)], np.int64)
    s = np.zeros(4, np.int64)
    for c0 in range(4):
        c = ((4 + 8 * c0 - 8 * j) % 32) // 8
        s[c0] = cm[c] - (((int(cm.sum()) - int(cm[c])) * 21845) >> 16)
    return s


BOOST_SEL = [(np.abs(B) < 300) & ~IS_CONT & ~((B >= -11) & (B <= 3)) & (B % 32 == c) for c in (4, 12, 20, 28)]
BOOST_K = [round((1 << 16) / int(m.sum())) for m in BOOST_SEL]


def track(er, ei, wr, wi, off):
    """Per-bin normalised LMS on 16-QAM decisions, taps Q14, mu 2^-MU_SHIFT; updates the taps in place."""
    zr = sat((er * wr - ei * wi) >> 14, 16)
    zi = sat((er * wi + ei * wr) >> 14, 16)
    upd = ACTIVE & ~IS_CONT & ((B % 32) != off)
    dr, di = level(zr), level(zi)
    xr_, xi_ = dr - zr, di - zi
    m = er * er + ei * ei
    # w += mu e conj(E) / |E|^2, in Q14
    nr = xr_ * er + xi_ * ei
    ni = xi_ * er - xr_ * ei
    # nr, ni brought under 2^17 first, so the table product fits one multiplier: g = nr 2^14 / (16 m)
    s1 = np.maximum(bitlen(np.maximum(np.maximum(np.abs(nr), np.abs(ni)), 1)) - 17, 0)
    bl = bitlen(np.maximum(m, 1))
    mm = np.where(bl >= 9, np.maximum(m, 1) >> np.maximum(bl - 9, 0), np.maximum(m, 1) << np.maximum(9 - bl, 0))
    sh = bl - 20 + (28 - 14 + MU_SHIFT) - s1
    pr, pi = (nr >> s1) * RECIP[mm], (ni >> s1) * RECIP[mm]
    gr = np.where(sh >= 0, pr >> np.maximum(sh, 0), pr << np.maximum(-sh, 0))
    gi = np.where(sh >= 0, pi >> np.maximum(sh, 0), pi << np.maximum(-sh, 0))
    wr[:] = np.where(upd, sat(wr + gr, 18), wr)
    wi[:] = np.where(upd, sat(wi + gi, 18), wi)
    return zr, zi


def level(v):
    return np.where(np.abs(v) > 3 * A // 2, np.sign(v) * 2 * A, np.where(v >= 0, A, -A))


def demap(zr, zi, off):
    """Slots from +443 down, skipping this symbol's scattered pilots; bits b0..b3, descrambled; special count."""
    keep = RECORD_OK & ((B % 32) != off)
    idx = np.flatnonzero(keep)[::-1]
    r, i = zr[idx], zi[idx]
    n = np.arange(len(idx))
    b0 = (r > 0).astype(np.int64) ^ SCR_HP[2 * n]
    b1 = (i > 0).astype(np.int64) ^ SCR_HP[2 * n + 1]
    b2 = (np.abs(r) > 3 * A // 2).astype(np.int64) ^ SCR_LP[2 * n]
    b3 = (np.abs(i) > 3 * A // 2).astype(np.int64) ^ SCR_LP[2 * n + 1]
    special = int(np.sum((np.abs(r) > 3 * A // 2) & (np.abs(i) < 3 * A // 2)))
    return (b0 | b1 << 1 | b2 << 2 | b3 << 3).astype(np.uint8), special * 100 > 55 * len(idx)


def assemble(out, nd=409):
    """Frames as the P4 would put them together: after a run, nd data symbols with specials left out, then the X two
    symbols before the next run; HP bits inverted where they are mostly ones (the 0/180 degree choice)."""
    runs = [s["t"] for k, s in enumerate(out) if s["train"] and (k == 0 or not out[k - 1]["train"])]
    frames = []
    for a, nxt in zip(runs, runs[1:]):
        b = a
        while b < len(out) and out[b]["train"]:
            b += 1
        xi = nxt - 2
        if b + nd > len(out) or xi < b or any(out[u]["slots"] is None for u in list(range(b, b + nd)) + [xi]):
            continue
        parts = [out[u]["slots"] for u in range(b, b + nd) if not out[u]["special"]] + [out[xi]["slots"]]
        s = np.concatenate(parts)
        if np.mean((s & 3) != 0) > 0.5:
            pass
        hp_zero = 1 - np.mean(np.concatenate([s & 1, (s >> 1) & 1]))
        if hp_zero < 0.5:
            s = s ^ 3
        frames.append((b, s, sum(1 for u in range(b, b + nd) if out[u]["special"])))
    return frames


def tables(out_dir):
    """The descrambler ROM and the constants header the stage B RTL reads."""
    with open(os.path.join(out_dir, "hdz_sb_scr.hex"), "w") as f:
        for n in range(824):
            f.write(f"{SCR_HP[2 * n] | SCR_HP[2 * n + 1] << 1 | SCR_LP[2 * n] << 2 | SCR_LP[2 * n + 1] << 3:x}\n")
    gaps = np.diff(CONT)
    with open(os.path.join(out_dir, "hdz_sb.vh"), "w") as f:
        f.write("// Written by models/hdz_stageb.py tables(): stage B's constants.\n")
        f.write(f"localparam signed [63:0] SLOPE_K = {SLOPE_K}, MEAN_K = {MEAN_K};\n")
        f.write(f"localparam signed [15:0] GAIN_Q11 = {CORDIC_GAIN_Q11};\n")
        f.write(f"localparam signed [24:0] LV_A = {A}, LV_2A = {2 * A}, LV_T = {3 * A // 2};\n")
        for name, vals, w in (("cont_pos", CONT, 11), ("gap", gaps, 8), ("gap_k", [GAP_K[int(g)] for g in gaps], 16)):
            f.write(f"function signed [{w}:0] {name}(input [4:0] q);\n    case (q)\n")
            f.write("".join(f"        {k}: {name} = {int(v)};\n" for k, v in enumerate(vals)))
            f.write(f"        default: {name} = 0;\n    endcase\nendfunction\n")
        f.write("function cont_neg(input [4:0] q);\n    case (q)\n")
        f.write("".join(f"        {k}: cont_neg = 1'b1;\n" for k, v in enumerate(CONT_VALUE) if v < 0))
        f.write("        default: cont_neg = 1'b0;\n    endcase\nendfunction\n")
        f.write("function [16:0] boost_k(input [1:0] c);\n    case (c)\n")
        f.write("".join(f"        {c}: boost_k = {BOOST_K[c]};\n" for c in range(4)))
        f.write("    endcase\nendfunction\n")


def main(args):
    if args and args[0] == "--tables":
        tables(args[1] if len(args) > 1 else "fpga/rtl")
        return
    prefix = args[0].removesuffix(".bin")
    samples = int(args[1]) if len(args) > 1 else 4_000_000
    i, q = F.lanes(prefix, samples)
    tr = {}
    F.front(i, q, gain=F.load_gain(), trace=tr)
    out = stage_b(tr["fr"], tr["fi"], tr["gain_out"], tr["agcs"], tr["offs"], tr["starts"])
    frames = assemble(out)
    d = sys.argv[3] if len(sys.argv) > 3 else None
    for k, (b, s, nsp) in enumerate(frames):
        print(f"frame {k}: data from symbol {b}, {len(s)} slots, {nsp} specials")
        if d:
            os.makedirs(d, exist_ok=True)
            s.tofile(os.path.join(d, f"f{k}.slots.bin"))


if __name__ == "__main__":
    main(sys.argv[1:])
