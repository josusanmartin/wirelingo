"""Export an assembled program as a MicroPython snippet for tools/micropython/protoemu.py.

    python -m pe.export firmware/uart_tx.pasm --core 0 --out-pins 8,1 --side-pins 8 --clkdiv 52.083

(52.083 is 48 MHz / (8 * 115200): 115200 baud at the release chip's clock.)
No chip is attached, so the geometry checked is --profile: pkg3 (the release
chip: 3 cores, so --core 0, 1 or 2; the default), tapeout (2 cores) or full (4).
A source, option or geometry error is one line on stderr and exit status 2.
"""
import argparse

from . import asm, host, isa
from .profile import PROFILES


def add_program_args(ap):
    """The options python -m pe.export and python -m pe.run share."""
    ap.add_argument("file")
    ap.add_argument("--program", help="select a named .program from a multi-program file")
    ap.add_argument("--core", type=int, default=0)
    ap.add_argument("--base", type=int)
    ap.add_argument("--profile", choices=list(PROFILES), default="pkg3",
                    help="chip geometry: pkg3 = the release chip, 3 cores (default)")
    ap.add_argument("-D", "--define", action="append", default=[],
                    help="NAME=value; wins over a .define of NAME in the file")
    ap.add_argument("--out-pins", help="BASE,COUNT")
    ap.add_argument("--set-pins", help="BASE,COUNT")
    ap.add_argument("--side-pins", type=int)
    ap.add_argument("--in-pins", type=int)
    ap.add_argument("--clkdiv", type=float, help="clocks per tick, e.g. 52.083")


def program(ap, a):
    """(prog, base, profile, cfg_kw, writes) for parsed arguments `a`: the
    program assembled, checked against the profile and turned into
    host.load_program's register writes. Anything wrong with the source, the
    options or the geometry ends in ap.error (one line, exit status 2)."""
    profile = PROFILES[a.profile]
    try:
        defs = {}
        for d in a.define:
            k, eq, v = d.partition("=")
            if not eq or not k:
                raise ValueError(f"--define takes NAME=value, got {d!r}")
            defs[k] = int(v, 0)
        with open(a.file) as source:
            text = source.read()
        if a.program is None:
            prog = asm.assemble(text, defs)
        else:
            matches = [p for p in asm.assemble_all(text, defs) if p.name == a.program]
            if len(matches) != 1:
                raise ValueError(f"--program {a.program!r} must match exactly one .program (got {len(matches)})")
            prog = matches[0]
        base = a.base if a.base is not None else (prog.origin if prog.origin is not None else a.core * 256)
        kw = {}
        if a.out_pins:
            kw["out_pins"] = tuple(int(x, 0) for x in a.out_pins.split(","))
        if a.set_pins:
            kw["set_pins"] = tuple(int(x, 0) for x in a.set_pins.split(","))
        if a.side_pins is not None:
            kw["side_pins"] = a.side_pins
        if a.in_pins is not None:
            kw["in_pins"] = a.in_pins
        if a.clkdiv:
            i, f = isa.clkdiv_fields(a.clkdiv)
            kw["clkdiv"] = (i << 8) | f
        writes = host.load_program(a.core, prog, base, profile=profile, **kw)
    except (asm.AsmError, ValueError, OSError) as e:
        msg = str(e)
        if "no instruction bank" in msg:
            msg += (f": --core {a.core} with --profile {a.profile} ({profile.ncores} cores, numbered from 0; "
                    "pkg3 is the release chip with 3, full has 4)")
        ap.error(msg)
    return prog, base, profile, kw, writes


def main(argv=None):
    ap = argparse.ArgumentParser(prog="python -m pe.export", description=__doc__.split("\n")[0])
    add_program_args(ap)
    a = ap.parse_args(argv)
    prog, base, profile, kw, _ = program(ap, a)
    c = host.core_config(prog, **kw)
    words = prog.relocate(base)
    wrap = (base + prog.wrap_bottom) | ((base + prog.wrap_top) << 16)
    print(f"# {prog.name}: {len(words)} words at {base}, profile {profile.name}")
    print(f"pe.load(core={a.core}, base={base}, words=[{', '.join(hex(w) for w in words)}],")
    print(f"        clkdiv={c['clkdiv']:#x}, pinctrl0={c['pinctrl0']:#x}, pinctrl1={c['pinctrl1']:#x},")
    # `.data` table words by index: the board's loader would otherwise check them as jumps
    tables = f", data={sorted(prog.data)}" if prog.data else ""
    print(f"        shiftctrl={c['shiftctrl']:#x}, wrap={wrap:#x}{tables})")


if __name__ == "__main__":
    main()
