#!/usr/bin/env python3
"""Run one of the board demos' --model paths with the cycle model at a given core
count, unmodified:

    python3 fpga/kv260/host/model_cores.py 3 postfreeze_demo.py --model --save m.json

The wrapper sets the default geometry of ModelHost and Chip to N cores and N
banks (ID 0x50453303 at 3). It accepts the reviewed --model demos below and
eth_tap.py's model probe. The demo runs as its own __main__ with the validated
arguments and supplies the exit status:

    python3 fpga/kv260/host/model_cores.py 3 eth_tap.py --backend fpga-model --probe
"""
import argparse
import pathlib
import runpy
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]

# Each of these main functions branches on --model before opening a rig.
# The value lists any additional options that are usable on that model path.
MODEL_DEMOS = {
    "postfreeze_demo.py": (),
    "postfreeze2_demo.py": ("--plans",),
    "postfreeze3_demo.py": ("--plans",),
    "spi_uart_demo.py": (),
    "legacy_demo.py": ("--plans",),
    "usb_replay_demo.py": ("--plans",),
}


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


def validate_model_args(demo, argv):
    """Accept the options of the reviewed model path, with one mode selector."""
    parser = argparse.ArgumentParser(prog=f"model_cores.py N {demo}", allow_abbrev=False)
    parser.add_argument("--save")
    if demo == "eth_tap.py":
        # The probe uses the fabric model without opening a TAP. In the
        # underlying CLI, measurement takes priority over backend dispatch.
        parser.add_argument("--backend", action="append", choices=("fpga-model",), required=True)
        parser.add_argument("--probe", action="store_true", required=True)
        parser.add_argument("--clock", type=float, choices=(40, 50))
        parser.add_argument("--sck-div", type=int)
        parser.add_argument("--single", action="store_true")
        parser.add_argument("--host-ip")
        parser.add_argument("--chip-ip")
        args = parser.parse_args(argv)
        if len(args.backend) != 1:
            parser.error("specify --backend fpga-model once")
    else:
        if demo not in MODEL_DEMOS:
            parser.error("demo is not in the model entry-point allowlist")
        parser.add_argument("--model", action="count", required=True)
        for option in MODEL_DEMOS[demo]:
            parser.add_argument(option)
        if demo == "usb_replay_demo.py":
            parser.add_argument("--plan-only", action="store_true")
        parser.add_argument("cases", nargs="*")
        if parser.parse_args(argv).model != 1:
            parser.error("specify --model once")


def main(argv):
    if len(argv) < 3 or argv[0] not in ("2", "3", "4"):
        sys.exit(__doc__)
    n, demo = int(argv[0]), HERE / pathlib.Path(argv[1]).name
    validate_model_args(demo.name, argv[2:])
    if not demo.is_file():
        sys.exit(f"no {demo.name} in {HERE}")
    ident = set_cores(n)
    from pe.modelhost import ModelHost
    got = ModelHost().read(0x800)
    print(f"[model_cores] cycle model at {n} cores, {n} banks: ID 0x{got:08X}", flush=True)
    if got != ident:
        sys.exit(f"the model's ID is 0x{got:08X}, not 0x{ident:08X}")
    original_argv = sys.argv
    try:
        sys.argv = [str(demo)] + argv[2:]
        runpy.run_path(str(demo), run_name="__main__")
    finally:
        sys.argv = original_argv


if __name__ == "__main__":
    main(sys.argv[1:])
