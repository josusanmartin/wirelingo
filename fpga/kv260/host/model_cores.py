#!/usr/bin/env python3
"""Run one of the board demos' --model paths with the cycle model at a given core
count, unmodified:

    python3 fpga/kv260/host/model_cores.py 3 postfreeze_demo.py --model --save m.json

The cycle model (pe.modelhost.ModelHost, pe.sim.Chip) defaults to sim.NCORES (4)
cores and 4 banks; the KV260 builds hold 3 (protoemu3c, protoemu3c48,
protoemu3c12ma) or 2. Every model a demo builds after this has N cores and N
banks, so its ID register and enable masks are the build's (pe_kria.BUILDS:
0x50453303 at 3). The demo runs as its own __main__ with the remaining
arguments; its exit status is this one's. Nothing here touches a board: the
demo must be given --model, or eth_tap.py's --backend fpga-model (refused
otherwise):

    python3 fpga/kv260/host/model_cores.py 3 eth_tap.py --backend fpga-model --probe
"""
import pathlib
import runpy
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]


def set_cores(n):
    """ModelHost() and sim.Chip() with no core count build n cores and n banks."""
    for p in (str(ROOT / "tools"), str(ROOT / "tools/micropython"), str(HERE)):
        if p not in sys.path:
            sys.path.insert(0, p)
    from pe import modelhost, sim
    mh = modelhost.ModelHost.__init__
    names = mh.__code__.co_varnames[1:mh.__code__.co_argcount]
    d = dict(zip(names[-len(mh.__defaults__):], mh.__defaults__), ncores=n, nbanks=n)
    mh.__defaults__ = tuple(d[k] for k in names[-len(mh.__defaults__):])
    ch = sim.Chip.__init__
    names = ch.__code__.co_varnames[1:ch.__code__.co_argcount]
    d = dict(zip(names[-len(ch.__defaults__):], ch.__defaults__), ncores=n, nbanks=n)
    ch.__defaults__ = tuple(d[k] for k in names[-len(ch.__defaults__):])
    return sim.id_value(n, n)


def on_model(rest):
    """--model, or eth_tap.py's --backend model / fpga-model."""
    return "--model" in rest or any(a == "--backend" and b in ("model", "fpga-model") for a, b in zip(rest, rest[1:]))


def main(argv):
    if len(argv) < 3 or argv[0] not in ("2", "3", "4") or not on_model(argv[2:]):
        sys.exit(__doc__)
    n, demo = int(argv[0]), HERE / pathlib.Path(argv[1]).name
    if not demo.is_file():
        sys.exit(f"no {demo.name} in {HERE}")
    ident = set_cores(n)
    from pe.modelhost import ModelHost
    got = ModelHost().read(0x800)
    print(f"[model_cores] cycle model at {n} cores, {n} banks: ID 0x{got:08X}", flush=True)
    if got != ident:
        sys.exit(f"the model's ID is 0x{got:08X}, not 0x{ident:08X}")
    sys.argv = [str(demo)] + argv[2:]
    runpy.run_path(str(demo), run_name="__main__")


if __name__ == "__main__":
    main(sys.argv[1:])
