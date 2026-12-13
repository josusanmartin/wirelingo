"""Host-side helpers: turn programs + pin assignments into register writes.

Everything here is transport-agnostic: functions return lists of (addr, data)
register writes that can be sent over SPI (cocotb, RP2350 MicroPython) or
applied directly to the model.
"""
from . import isa, sim
from .profile import resolve, validate_image

CMD_WRITE, CMD_READ, CMD_WRITE_FIXED, CMD_READ_FIXED = 0x02, 0x03, 0x0A, 0x0B
QUAD = 0x40        # cmd | QUAD: address and data 4 bits per SCK (HOSTCFG.QUAD_EN)
READ_DUMMY = 1     # dummy bytes (8 SCK) between a read's address and its data (1-bit)


def spi_frame(cmd, addr, words=(), nread=0):
    """Bytes for one 1-bit SPI transaction. Reads get the dummy byte and
    4*nread zero bytes; their data starts at byte 3 + READ_DUMMY."""
    b = bytearray([cmd, (addr >> 8) & 0xFF, addr & 0xFF])
    for w in words:
        b += w.to_bytes(4, "big")
    if cmd & 1:
        b += bytes(READ_DUMMY + 4 * nread)
    return bytes(b)


def clkdiv_for(f_clk, f_tick):
    """CLKDIV value giving f_tick ticks/s from f_clk."""
    i, f = isa.clkdiv_fields(f_clk / f_tick)
    return (i << 8) | f


def _int(v, lo, hi):
    return isinstance(v, int) and not isinstance(v, bool) and lo <= v <= hi


def _bit(v):
    return type(v) in (bool, int) and v in (0, 1)


def checked_shift(key, value):
    """Validate each field before packing SHIFTCTRL or predicting FIFO stalls."""
    if not (isinstance(value, (tuple, list)) and len(value) == 3 and _int(value[2], 1, 32)):
        raise ValueError(f"{key} must be (right, auto, threshold 1..32), got {value!r}")
    right, auto, threshold = value
    if not (_bit(right) and _bit(auto)):
        raise ValueError(f"{key} right and auto must be 0 or 1")
    return bool(right), bool(auto), threshold


def _check_config(cfg, clkdiv):
    """ValueError unless every pin base is 0..31, the OUT count 0..32, the SET
    count 0..5, a shift threshold 1..32 and CLKDIV a 16.8 value with INT >= 1."""
    for k, most in (("out_pins", 32), ("set_pins", 5)):
        v = cfg.get(k, (0, 0))
        if not (isinstance(v, (tuple, list)) and len(v) == 2 and _int(v[0], 0, 31) and _int(v[1], 0, most)):
            raise ValueError(f"{k} must be (base 0..31, count 0..{most}), got {v!r}")
    for k in ("side_pins", "in_pins"):
        if not _int(cfg.get(k, 0), 0, 31):
            raise ValueError(f"{k} must be a pin base 0..31, got {cfg[k]!r}")
    for k in ("shift_out", "shift_in"):
        cfg[k] = checked_shift(k, cfg.get(k, (False, False, 32)))
    if not _bit(cfg.get("fjoin", False)):
        raise ValueError("fjoin must be 0 or 1")
    if clkdiv is not None and not _int(clkdiv, 0x100, 0xFFFFFF):
        raise ValueError(f"clkdiv must be a CLKDIV register value 0x100..0xFFFFFF (INT << 8 | FRAC; "
                         f"host.clkdiv_for computes one), got {clkdiv!r}")


def core_config(prog, *, out_pins=None, set_pins=None, side_pins=None, in_pins=None,
                shift_out=None, shift_in=None, clkdiv=None):
    """Compute CLKDIV/PINCTRL0/PINCTRL1/SHIFTCTRL values for a program.
    Keyword args override the program's own directives. An override outside
    its register field is a ValueError (the same ranges as the assembler's
    directives, docs/asm.md): it is never masked into another pin or count."""
    cfg = dict(prog.config)
    for k, val in (("out_pins", out_pins), ("set_pins", set_pins), ("side_pins", side_pins),
                   ("in_pins", in_pins), ("shift_out", shift_out), ("shift_in", shift_in)):
        if val is not None:
            cfg[k] = val
    _check_config(cfg, clkdiv)
    ob, oc = cfg.get("out_pins", (0, 0))
    sb, scnt = cfg.get("set_pins", (0, 0))
    pinctrl0 = (ob & 31) | ((oc & 63) << 8) | ((sb & 31) << 16) | ((scnt & 7) << 24)
    sideb = cfg.get("side_pins", 0)
    inb = cfg.get("in_pins", 0)
    pinctrl1 = ((sideb & 31) | (prog.side_count << 8) | (prog.side_opt << 12)
                | (prog.side_pindir << 13) | ((inb & 31) << 16))
    osr_right, autopull, pull_th = cfg["shift_out"]
    isr_right, autopush, push_th = cfg["shift_in"]
    shiftctrl = (int(osr_right) | (int(isr_right) << 1) | (int(autopull) << 2) | (int(autopush) << 3)
                 | (int(cfg.get("fjoin", False)) << 4) | ((pull_th & 31) << 8) | ((push_th & 31) << 16))
    if clkdiv is None:
        i, f = cfg.get("clkdiv", (1, 0))
        clkdiv = (i << 8) | f
    return dict(clkdiv=clkdiv, pinctrl0=pinctrl0, pinctrl1=pinctrl1, shiftctrl=shiftctrl)


INPUT_PADS = tuple(range(8)) + tuple(range(16, 21))   # uio0..7 = P0-P7, ui0..4 = P16-P20


def input_pad(pin, *, avoid=()):
    """pin, if a core can read it as a pad input (docs/isa.md §2: P0-P7 on
    uio, P16-P20 on ui0..4) and it is not one of `avoid`; else ValueError."""
    if not isinstance(pin, int) or isinstance(pin, bool) or pin not in INPUT_PADS or pin in avoid:
        raise ValueError("input pin must be a pad input P0-P7 or P16-P20%s, got %r"
                         % (", not %s" % sorted(avoid) if avoid else "", pin))
    return pin


def load_program(core, prog, base=None, *, profile=None, chip_id=None, **cfg_kw):
    """Register writes to load `prog` into IMEM at `base` and configure `core`.
    The core must be disabled. Doesn't enable it. The geometry checked is
    profile.resolve(profile, chip_id): an explicit profile, else the chip's
    ID if the caller read one, else TAPEOUT."""
    if base is None:
        base = prog.origin if prog.origin is not None else core * 256
    if not prog.words:
        raise ValueError("program must not be empty")
    if prog.wrap_top is None:
        raise ValueError("program has no wrap top")
    words = prog.relocate(base)
    wrap = (base + prog.wrap_bottom) | ((base + prog.wrap_top) << 16)
    validate_image(core, words, base, wrap, resolve(profile, chip_id), data=prog.data)   # `.data` tables are not jumps
    w = [(base + i, word) for i, word in enumerate(words)]
    c = core_config(prog, **cfg_kw)
    reg = lambda off: sim.core_reg(core, off)
    w += [
        (reg(sim.C_CLKDIV), c["clkdiv"]),
        (reg(sim.C_PINCTRL0), c["pinctrl0"]),
        (reg(sim.C_PINCTRL1), c["pinctrl1"]),
        (reg(sim.C_SHIFTCTRL), c["shiftctrl"]),
        (reg(sim.C_ENTRY), base),
        (reg(sim.C_WRAP), wrap),
    ]
    return w


def pin_owner_writes(owners, *, profile=None, chip_id=None):
    """owners: dict pin -> core. Returns writes for PIN_OWNER_LO/HI (others -> core 0).
    Owners must exist in profile.resolve(profile, chip_id), as for load_program."""
    profile = resolve(profile, chip_id)
    lo = hi = 0
    for p, c in owners.items():
        if not isinstance(p, int) or not 0 <= p < 32:
            raise ValueError("pin must be in 0..31")
        if not isinstance(c, int) or not 0 <= c < profile.ncores:
            raise ValueError("pin owner does not exist in selected profile")
        if p < 16:
            lo |= c << (2 * p)
        else:
            hi |= c << (2 * (p - 16))
    return [(sim.A_POWN_LO, lo), (sim.A_POWN_HI, hi)]


def start_writes(mask, enabled_before=0):
    """Restart and enable selected cores, retaining existing enables.

    CTRL has four enable bits. Geometry-aware callers can further restrict
    these masks via profile.enable_mask before building the write.
    """
    if any(type(m) is not int or not 0 <= m < 16 for m in (mask, enabled_before)):
        raise ValueError("CTRL masks must fit the four enable bits")
    return [(sim.A_CTRL, enabled_before | mask | (mask << 8))]


def coalesce(writes):
    """Group consecutive-address writes into (addr, [words]) bursts."""
    bursts = []
    for a, d in writes:
        if bursts and bursts[-1][0] + len(bursts[-1][1]) == a:
            bursts[-1][1].append(d)
        else:
            bursts.append((a, [d]))
    return bursts
