"""hdz_sb_in.v against models/hdz_stageb.py's step 1 and coherence, bit for bit, on a capture's first symbols.

    uv run --with numpy python models/hdz_sb_in_check.py CAPTURE_PREFIX [symbols]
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


def main(prefix, nsym=24):
    i, q = F.lanes(prefix.removesuffix(".bin"), nsym * 1564 + 200_000)
    tr = {}
    F.front(i, q, gain=F.load_gain(), trace=tr)
    st = {}
    S.stage_b(tr["fr"][:nsym], tr["fi"][:nsym], tr["gain_out"], tr["agcs"], tr["offs"], tr["starts"], trace=st)
    with tempfile.TemporaryDirectory() as d:
        with open(os.path.join(d, "hdz_sb_in_in.txt"), "w") as f:
            f.write(f"{nsym}\n")
            for t in range(nsym):
                f.write(f"{tr['offs'][t]} {int(tr['starts'][t][2])}\n")
                vr, vi = st["vin"][t]
                f.write("".join(f"{a} {b}\n" for a, b in zip(vr, vi)))
        os.makedirs(os.path.join(d, "fpga/rtl"))
        os.symlink(os.path.join(ROOT, "fpga/rtl/hdz_nco.hex"), os.path.join(d, "fpga/rtl/hdz_nco.hex"))
        subprocess.run(["iverilog", "-g2012", "-o", os.path.join(d, "tb"), os.path.join(ROOT, "fpga/sim/hdz_sb_in_tb.v"),
                        os.path.join(ROOT, "fpga/rtl/hdz_sb_in.v"), os.path.join(ROOT, "fpga/rtl/mul18.v")], check=True)
        subprocess.run(["vvp", "-n", "tb"], cwd=d, check=True, stdout=subprocess.DEVNULL)
        lines = open(os.path.join(d, "hdz_sb_in_out.txt")).read().split("\n")
    bad = 0
    for t in range(nsym):
        blk = lines[t * 1025:(t + 1) * 1025]
        coh, nr, ni, ex, ep = (int(v) for v in blk[0].split())
        x = np.array([[int(v) for v in l.split()] for l in blk[1:]])
        xr, xi = st["x"][t]
        ok_x = np.array_equal(x[:, 0], xr) and np.array_equal(x[:, 1], xi)
        want = st.get("coh", {}).get(t)
        ok_c = (want is None and not coh) or (want is not None and coh and (nr, ni, ex, ep) == tuple(int(v) for v in want))
        if not (ok_x and ok_c):
            bad += 1
            k = np.flatnonzero((x[:, 0] != xr) | (x[:, 1] != xi))
            print(f"symbol {t}: X {'ok' if ok_x else f'{len(k)} bins differ, first {k[:3]}'}, sums rtl {coh, nr, ni, ex, ep} "
                  f"model {want}")
    print(f"{nsym - bad} of {nsym} symbols bit for bit")
    return bad


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], *(int(a) for a in sys.argv[2:3])) and 1)
