"""Stage B in RTL (hdz_sb_in.v, hdz_sb_pass.v) against models/hdz_stageb.py, bit for bit: every symbol's flags and
slots, on a capture's first symbols.

    uv run --with numpy python models/hdz_sb_check.py CAPTURE_PREFIX [symbols]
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
RTL = ["hdz_sb_in.v", "hdz_sb_pass.v", "hdz_cordic.v", "hdz_recip.v"]


def main(prefix, nsym=1400):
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
        for h in ("hdz_nco.hex", "hdz_recip.hex", "hdz_sb_scr.hex"):
            os.symlink(os.path.join(ROOT, "fpga/rtl", h), os.path.join(d, "fpga/rtl", h))
        subprocess.run(["iverilog", "-g2012", "-I", os.path.join(ROOT, "fpga/rtl"), "-o", os.path.join(d, "tb"),
                        os.path.join(ROOT, "fpga/sim/hdz_sb_tb.v")] + [os.path.join(ROOT, "fpga/rtl", r) for r in RTL],
                       check=True)
        r = subprocess.run(["vvp", "-n", "tb"], cwd=d, check=True, capture_output=True, text=True)
        print("\n".join(l for l in r.stdout.splitlines() if l.startswith(("overruns", "DBG"))))
        lines = open(os.path.join(d, "hdz_sb_out.txt")).read().split("\n")
    bad = 0
    for t in range(nsym):
        f = [int(v) for v in lines[2 * t].split()]
        got_slots = lines[2 * t + 1]
        o = out[t]
        want = [t, int(st["hi"][t]), int(o["data"]), int(o["frame_start"]), int(o["special"]),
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
    sys.exit(main(sys.argv[1], *(int(a) for a in sys.argv[2:3])) and 1)
