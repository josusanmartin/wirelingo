"""Export an assembled program as a MicroPython snippet for tools/micropython/protoemu.py.

    python -m pe.export firmware/uart_tx.pasm --core 0 --out-pins 8,1 --side-pins 8 --clkdiv 52.083

(52.083 is 48 MHz / (8 * 115200): 115200 baud at the release chip's clock.)
No chip is attached, so the geometry checked is --profile: pkg3 (the release
chip: 3 cores, so --core 0, 1 or 2; the default), tapeout (2 cores) or full (4).
A source, option or geometry error is one line on stderr and exit status 2.
"""
import argparse

from . import asm, host, isa, sim
from .profile import PROFILES


def parse_crc(spec):
    """Parse --crc POLY,WIDTH[,IN_TAP[,OUT_TAP]] -> (crcctrl, poly_hi, width).

    WIDTH is 1..32, POLY fits in 32 bits, IN_TAP/OUT_TAP are 0 or 1 (default 1, 0).
    """
    parts = [p.strip() for p in spec.split(",")]
    if not 2 <= len(parts) <= 4:
        raise ValueError(f"--crc takes POLY,WIDTH[,IN_TAP[,OUT_TAP]], got {spec!r}")
    poly = int(parts[0], 0)
    width = int(parts[1], 0)
    in_tap = int(parts[2], 0) if len(parts) >= 3 else 1
    out_tap = int(parts[3], 0) if len(parts) >= 4 else 0
    if not 1 <= width <= 32:
        raise ValueError(f"--crc WIDTH must be 1..32, got {width}")
    if poly < 0 or poly >> 32:
        raise ValueError(f"--crc POLY must fit in 32 bits, got {poly:#x}")
    if in_tap not in (0, 1) or out_tap not in (0, 1):
        raise ValueError(f"--crc IN_TAP/OUT_TAP must be 0 or 1, got {in_tap}, {out_tap}")
    w = width - 1
    crcctrl = (poly & 0xFFFF) | ((w & 15) << 16) | (in_tap << 20) | (out_tap << 21) | (((w >> 4) & 1) << 23)
    poly_hi = (poly >> 16) & 0xFFFF
    return crcctrl, poly_hi, width


def _parse_uint(flag, text, bits):
    val = int(text, 0)
    if val < 0 or val >> bits:
        raise ValueError(f"{flag} must fit in {bits} bits, got {val:#x}")
    return val


def resolve_crc_writes(a):
    """Return [(core_reg_offset, value), ...] for any CRC configuration options on `a`.

    Supports both the structured `--crc POLY,WIDTH[,IN_TAP[,OUT_TAP]]` form and
    direct register-level `--crc-ctrl` / `--crc-poly` / `--crc-poly-hi` / `--crc-init`
    options (plus `--crcctrl` / `--crcpoly` / `--crcpoly-hi` / `--crcinit` aliases).
    Writes C_CRCCTRL before C_POLY_HI and C_CRC so width > 16 is armed before C_CRC.
    """
    crc_spec = getattr(a, "crc", None)
    crc_ctrl = getattr(a, "crc_ctrl", None)
    crc_poly = getattr(a, "crc_poly", None)
    crc_poly_hi = getattr(a, "crc_poly_hi", None)
    crc_init = getattr(a, "crc_init", None)

    if crc_spec is not None:
        if any(x is not None for x in (crc_ctrl, crc_poly, crc_poly_hi)):
            raise ValueError("--crc cannot be combined with --crc-ctrl/--crc-poly/--crc-poly-hi")
        crcctrl, poly_hi, width = parse_crc(crc_spec)
        out = [(sim.C_CRCCTRL, crcctrl)]
        if width > 16:
            out.append((sim.C_POLY_HI, poly_hi))
        if crc_init is not None:
            out.append((sim.C_CRC, _parse_uint("--crc-init", crc_init, 32)))
        return out

    if crc_ctrl is None:
        if crc_poly is not None:
            raise ValueError("--crc-poly requires --crc-ctrl")
        if crc_init is not None:
            raise ValueError("--crc-init requires --crc")
        if crc_poly_hi is not None:
            return [(sim.C_POLY_HI, _parse_uint("--crc-poly-hi", crc_poly_hi, 16))]
        return []

    ctrl_val = _parse_uint("--crc-ctrl", crc_ctrl, 32)
    poly_hi_val = None
    if crc_poly is not None:
        poly_val = _parse_uint("--crc-poly", crc_poly, 32)
        ctrl_val = (ctrl_val & ~0xFFFF) | (poly_val & 0xFFFF)
        crc_w = ((ctrl_val >> 16) & 15) | (((ctrl_val >> 23) & 1) << 4)
        if (poly_val >> 16) or crc_w >= 16:
            poly_hi_val = (poly_val >> 16) & 0xFFFF
    if crc_poly_hi is not None:
        hi = _parse_uint("--crc-poly-hi", crc_poly_hi, 16)
        if crc_poly is not None and (int(crc_poly, 0) >> 16) not in (0, hi):
            raise ValueError("--crc-poly-hi conflicts with upper 16 bits of --crc-poly")
        poly_hi_val = hi

    out = [(sim.C_CRCCTRL, ctrl_val)]
    if poly_hi_val is not None:
        out.append((sim.C_POLY_HI, poly_hi_val))
    if crc_init is not None:
        out.append((sim.C_CRC, _parse_uint("--crc-init", crc_init, 32)))
    return out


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
    ap.add_argument("--crc", help="POLY,WIDTH[,IN_TAP[,OUT_TAP]] for CRCCTRL/POLY_HI (e.g. 0x07,8,1,0)")
    ap.add_argument("--crc-ctrl", "--crcctrl", dest="crc_ctrl",
                    help="raw 32-bit CRCCTRL register value (e.g. 0x00270007 for CRC-8 OUT_TAP)")
    ap.add_argument("--crc-poly", "--crcpoly", dest="crc_poly",
                    help="32-bit CRC polynomial (sets CRCCTRL[15:0] and POLY_HI; requires --crc-ctrl)")
    ap.add_argument("--crc-poly-hi", "--crcpoly-hi", dest="crc_poly_hi",
                    help="16-bit POLY_HI register value (POLY[31:16] for CRC widths > 16)")
    ap.add_argument("--crc-init", "--crcinit", dest="crc_init",
                    help="initial CRC register value (requires --crc or --crc-ctrl; default 0)")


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
        if a.clkdiv is not None:
            i, f = isa.clkdiv_fields(a.clkdiv)
            kw["clkdiv"] = (i << 8) | f
        writes = host.load_program(a.core, prog, base, profile=profile, **kw)
        for off, val in resolve_crc_writes(a):
            writes.append((sim.core_reg(a.core, off), val))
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
    for off, val in resolve_crc_writes(a):
        print(f"pe.write(pe.core_reg({a.core}, {off}), {val:#x})")


if __name__ == "__main__":
    main()
