"""Stage B in RTL (hdz_sb_in.v, hdz_sb_pass.v) against models/hdz_stageb.py, bit for bit: every symbol's flags and
slots, on a capture's first symbols. With --top, hdz_sb.v as hdz_top runs it, through its clock crossings and bus
words.

    uv run --with numpy python models/hdz_sb_check.py CAPTURE_PREFIX [symbols] [--top] [--kshift=N]
"""
import os
import subprocess
import sys
import tempfile

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hdz_front as F  # noqa: E402
import hdz_stageb as S  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RTL = ["hdz_sb_in.v", "hdz_sb_pass.v", "hdz_cordic_svc.v", "beat_delay.v", "mul18.v"]
TOP_RTL = RTL + ["hdz_sb.v", "async_fifo.v"]


def parse_words(words):
    """The bus words back into symbols: [t, hi, data, frame, special, off, n slots] and the slots as hex. Slot words
    come in pairs, six slots' HP bit pairs (b0 b1) then their LP pairs (b2 b3), the first slot on top."""
    syms, groups, half = [], [], None
    for w in words:
        kind, v = w >> 12, w & 0xFFF
        if kind == 1:
            if half is None:
                half = v
            else:
                hp, lp, half = half, v, None
                groups.append([(hp >> (11 - 2 * i) & 1) | (hp >> (10 - 2 * i) & 1) << 1 | (lp >> (11 - 2 * i) & 1) << 2
                               | (lp >> (10 - 2 * i) & 1) << 3 for i in range(6)])
        elif kind == 2:
            t = v
        elif kind == 3:
            n_last = v & 7
            flat = [x for g in groups[:-1] for x in g] + (groups[-1][:n_last] if groups and n_last else [])
            syms.append(([t, v >> 11 & 1, v >> 10 & 1, v >> 9 & 1, v >> 8 & 1, v >> 3 & 31, len(flat)],
                         "".join(f"{x:x}" for x in flat)))
            groups = []
    return syms


def main(prefix, nsym=1400, top=False, kshift=-1):
    S.K_SHIFT = kshift
    i, q = F.lanes(prefix.removesuffix(".bin"), nsym * 1564 + 200_000)
    tr = {}
    F.front(i, q, gain=F.load_gain(), trace=tr)
    nsym = min(nsym, len(tr["fr"]))
    st = {}
    out = S.stage_b(tr["fr"][:nsym], tr["fi"][:nsym], tr["gain_out"], tr["agcs"], tr["offs"], tr["starts"], trace=st)
    with tempfile.TemporaryDirectory() as d:
        with open(os.path.join(d, "hdz_sb_in.txt"), "w") as f:
            f.write(f"{nsym}\n")
            for t in range(nsym):
                f.write(f"{tr['offs'][t]} {int(tr['starts'][t][2])}\n")
                vr, vi = st["vin"][t]
                f.write("".join(f"{a} {b}\n" for a, b in zip(vr, vi)))
        os.makedirs(os.path.join(d, "fpga/rtl"))
        for h in ("hdz_nco.hex", "hdz_recip.hex"):
            os.symlink(os.path.join(ROOT, "fpga/rtl", h), os.path.join(d, "fpga/rtl", h))
        tb = "fpga/sim/hdz_sb_top_tb.v" if top else "fpga/sim/hdz_sb_tb.v"
        subprocess.run(["iverilog", "-g2012", f"-DKSHIFT=({'-' if kshift < 0 else ''}4'sd{abs(kshift)})", "-I", os.path.join(ROOT, "fpga/rtl"), "-o", os.path.join(d, "tb"),
                        os.path.join(ROOT, tb)] + [os.path.join(ROOT, "fpga/rtl", r) for r in (TOP_RTL if top else RTL)],
                       check=True)
        r = subprocess.run(["vvp", "-n", "tb"], cwd=d, check=True, capture_output=True, text=True)
        print("\n".join(l for l in r.stdout.splitlines() if l.startswith(("overrun", "DBG"))))
        if top:
            words = [int(l, 16) for l in open(os.path.join(d, "hdz_sb_words.txt")).read().split()]
            # as the P4 captures them: D6..D0 in bits 7..1, D13..D7 in bits 15..9, bits 0 and 8 set
            out_dir = os.path.join(ROOT, "captures/hdzsb")
            os.makedirs(out_dir, exist_ok=True)
            np.array([(w & 0x7F) << 1 | 1 | (w >> 7) << 9 | 0x100 for w in words], np.uint16).tofile(
                os.path.join(out_dir, os.path.basename(prefix.removesuffix(".bin")) + "-sim.u16"))
            got = parse_words(words)
            lines = []
            for f, sl in got:
                lines += [" ".join(str(v) for v in f), sl]
        else:
            lines = open(os.path.join(d, "hdz_sb_out.txt")).read().split("\n")
    bad = 0
    for t in range(nsym):
        if 2 * t + 1 >= len(lines):
            print(f"symbol {t}: missing from the RTL's output")
            bad += nsym - t
            break
        f = [int(v) for v in lines[2 * t].split()]
        got_slots = lines[2 * t + 1]
        o = out[t]
        want = [t & 0xFFF if top else t, int(st["hi"][t]), int(o["data"]), int(o["frame_start"]), int(o["special"]),
                o.get("offset", 0) if o["data"] else f[5], len(o["slots"]) if o["slots"] is not None else 0]
        want_slots = "".join(f"{v:x}" for v in o["slots"]) if o["slots"] is not None else ""
        if f != want or got_slots != want_slots:
            bad += 1
            if bad <= 5:
                k = next((n for n, (a, b) in enumerate(zip(got_slots, want_slots)) if a != b), None)
                print(f"symbol {t}: rtl {f} model {want}; slots differ from {k}")
    print(f"{nsym - bad} of {nsym} symbols bit for bit "
          f"({sum(1 for o in out if o['data'])} with slots, {sum(st['hi'].values())} training)")
    return bad


if __name__ == "__main__":
    ks = next((int(a.split("=")[1]) for a in sys.argv if a.startswith("--kshift=")), -1)
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    sys.exit(main(args[0], *(int(a) for a in args[1:2]), top="--top" in sys.argv, kshift=ks) and 1)
