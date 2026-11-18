"""Unit checks of stage B's arithmetic blocks against models/hdz_stageb.py: hdz_recip.v (times_recip), hdz_cordic.v
(cordic), on random and edge values.

    uv run --with numpy python models/hdz_unit_check.py
"""
import os
import subprocess
import sys
import tempfile

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hdz_stageb as S  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def sim(tb, rtl, infile, lines, outfile):
    with tempfile.TemporaryDirectory() as d:
        open(os.path.join(d, infile), "w").write(f"{len(lines)}\n" + "".join(lines))
        os.makedirs(os.path.join(d, "fpga/rtl"))
        for h in ("hdz_recip.hex",):
            os.symlink(os.path.join(ROOT, "fpga/rtl", h), os.path.join(d, "fpga/rtl", h))
        subprocess.run(["iverilog", "-g2012", "-o", os.path.join(d, "tb"), os.path.join(ROOT, tb)]
                       + [os.path.join(ROOT, r) for r in rtl], check=True)
        subprocess.run(["vvp", "-n", "tb"], cwd=d, check=True, stdout=subprocess.DEVNULL)
        return open(os.path.join(d, outfile)).read().split("\n")


def check_recip():
    rng = np.random.default_rng(1)
    v = np.concatenate([rng.integers(-(1 << 25), 1 << 25, 3000), [0, 1, -1, 3373, -(1 << 25)]])
    m = np.concatenate([2 ** rng.uniform(0, 39, 3000), [1, 2, 255, 256, 511]]).astype(np.int64)
    want = S.times_recip(v, m)
    fit = np.abs(want) < (1 << 55)          # the RTL's 56-bit output
    v, m, want = v[fit], m[fit], want[fit]
    got = np.array([int(x) for x in sim("fpga/sim/hdz_recip_tb.v", ["fpga/rtl/hdz_recip.v"], "recip_in.txt",
                                        [f"{a} {b}\n" for a, b in zip(v, m)], "recip_out.txt")[:len(v)]])
    bad = np.flatnonzero(got != want)
    print(f"hdz_recip: {len(v) - len(bad)} of {len(v)} bit for bit" + (f"; first {bad[:3]} rtl {got[bad[:3]]} model {want[bad[:3]]}" if len(bad) else ""))
    return len(bad)


def check_cordic():
    rng = np.random.default_rng(2)
    xs = np.concatenate([rng.integers(-(1 << 30), 1 << 30, 800), rng.integers(-(1 << 14), 1 << 14, 800),
                         [0, 1, -1, -(1 << 23), (1 << 23) - 1, -(1 << 36)]])
    ys = np.concatenate([rng.integers(-(1 << 30), 1 << 30, 800), rng.integers(-(1 << 14), 1 << 14, 800),
                         [1, 0, -1, 5, -(1 << 23), 1 << 35]])
    want = [S.cordic(a, b) for a, b in zip(xs, ys)]
    got = [tuple(int(v) for v in l.split()) for l in sim("fpga/sim/hdz_cordic_tb.v", ["fpga/rtl/hdz_cordic.v"],
                                                          "cordic_in.txt", [f"{a} {b}\n" for a, b in zip(xs, ys)],
                                                          "cordic_out.txt")[:len(xs)]]
    bad = [k for k in range(len(xs)) if got[k] != want[k]]
    print(f"hdz_cordic: {len(xs) - len(bad)} of {len(xs)} bit for bit" + (f"; first {bad[:3]}: rtl {[got[k] for k in bad[:3]]} model {[want[k] for k in bad[:3]]}" if bad else ""))
    return len(bad)


if __name__ == "__main__":
    sys.exit((check_recip() + check_cordic()) and 1)
