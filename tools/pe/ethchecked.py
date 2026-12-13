"""Build an autonomous 50 MHz checked Ethernet responder, one core on v0.3."""
from pathlib import Path

from . import asm, ethreply, host, isa, sim
from .profile import PKG3

FW = Path(__file__).resolve().parents[2] / "firmware" / "eth10_checked_reply.pasm"
CLOCK = 50_000_000
TD_PIN = 5  # uio[5] and uio[6]. Keep both enabled even between bursts.
TD_MASK = 3 << TD_PIN
DEFAULT_SRC = bytes.fromhex("02574c000002")
DEFAULT_DST = bytes.fromhex("0200deadbe01")
REQUEST = 0x88B5
RESPONSE = 0x88B6


def defines(threshold, *, dst=DEFAULT_DST, src=DEFAULT_SRC, payload=b"Wirelingo"):
    """The two field bytes and the final pad bit come from the running core."""
    if type(threshold) is not int or not 0 <= threshold <= 0xFFFF:
        raise ValueError("threshold must fit 16 bits")
    if not all(isinstance(a, bytes) and len(a) == 6 for a in (src, dst)):
        raise ValueError("source and destination must each be six bytes")
    if not isinstance(payload, bytes) or len(payload) > 43:
        raise ValueError("payload may contain up to 43 bytes after the returned field")
    fixed = dst + src + bytes(4) + payload + bytes(44 - len(payload))
    d = {f"D{i}": int.from_bytes(fixed[4 * i:4 * i + 4], "little") for i in range(15) if i != 3}
    d.update(THRESHOLD=threshold,
             REQUEST_TYPE=int.from_bytes(REQUEST.to_bytes(2, "big"), "little"),
             RESPONSE_TYPE=int.from_bytes(RESPONSE.to_bytes(2, "big"), "little"))
    return d


def program(threshold, **kwargs):
    return asm.assemble(FW.read_text(), defines(threshold, **kwargs))


def load_writes(threshold, *, td_pin=TD_PIN, **kwargs):
    """Reset-to-run on core 0. Pin 8 selects the older uo0/1 wiring."""
    if type(td_pin) is not int or td_pin not in (TD_PIN, ethreply.TD_PIN):
        raise ValueError("TD+ must be uio5 (5) or uo0 (8)")
    prog = program(threshold, **kwargs)
    ctrl, high = isa.crcctrl(0x04C11DB7, 32, in_tap=1, out_tap=1)
    writes = [(sim.A_CTRL, 1 << 16), (sim.A_LINECFG, 0)]
    if td_pin == TD_PIN:
        # From reset OD=0 and POUT=0. Drive idle through the same pads
        # used by the line unit, without a gap in OE at handoff.
        writes.append((sim.A_POE, TD_MASK))
    writes += host.load_program(0, prog, profile=PKG3, clkdiv=1 << 8)
    writes += [(sim.core_reg(0, sim.C_CRCCTRL), ctrl),
               (sim.core_reg(0, sim.C_POLY_HI), high),
               (sim.A_LINEDIV, ethreply.line_div(CLOCK)),
               (sim.A_LINEPINS, td_pin | (ethreply.RXP << 8)),
               (sim.A_LINECFG, ethreply.LINECFG)]
    return writes + host.start_writes(1)
