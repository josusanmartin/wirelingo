"""Run one program on the cycle model and print what its pins did.

    python -m pe.run hello.pasm --uart uo0 --vcd hello.vcd

Assembles FILE, loads it on one core of the model of the release chip (3 cores,
48 MHz; tools/pe/sim.py, the model the RTL is compared with clock by clock),
runs --cycles clocks and prints: each output pin that changed (a square wave's
high and low times, or the first changes), the bytes an 8N1 UART receiver reads
on --uart PIN, the words the program pushed to its RX FIFO, and the core's
state. --tx queues words for the program's TX FIFO, as a host would push them;
--ui holds ui[4:0] at a value; --drive makes uio pins outputs (PIN_OE: the uo
pins always are); --vcd writes the pins for GTKWave or PulseView.

Pins are named as in the assembler: uo0..uo6, uio0..uio7, or p0..p14.
The other program options are python -m pe.export's (--define, --clkdiv,
--out-pins, --crc, --crc-ctrl, --crc-poly, --crc-poly-hi, --crc-init, ...).
What this prints is model evidence, not a measurement.
"""
import argparse
import bisect

from . import asm, export, host, sim, sigrok
from .modelhost import ModelHost

NPINS = 15                                  # P0-P7 = uio0-7, P8-P14 = uo0-6: the pins with a pad output


def pin_name(p):
    return f"uio{p}" if p < 8 else f"uo{p - 8}"


def pin_number(s):
    p = asm.PIN_ALIASES.get(s.strip().lower())
    if p is None or p >= NPINS:
        raise ValueError(f"pin {s!r}: use uo0..uo6, uio0..uio7 or p0..p14")
    return p


def record(mh):
    """Record every level change of P0..P14 on every clock the model steps
    from now on (host bus cycles included): returns {pin: [(clock, level), ...]},
    filled as the model runs; the first entry is the level at the first clock."""
    edges = {p: [] for p in range(NPINS)}
    step = mh.chip.step

    def recorded(*a, **k):
        step(*a, **k)
        level = mh.bus_uio() | (mh.chip.outputs()[0] << 8)
        for p in range(NPINS):
            b = (level >> p) & 1
            if not edges[p] or edges[p][-1][1] != b:
                edges[p].append((mh.chip.cycle, b))
    mh.chip.step = recorded
    return edges


def simulate(writes, core, profile, cycles, tx=(), ui=0, drive=0):
    """Apply load_program's writes to a fresh model, start `core`, run `cycles`
    clocks. Returns (model host, pin changes as record() with clock 0 = the
    start write, the words popped from the RX FIFO, the tx words never taken)."""
    mh = ModelHost(ncores=profile.ncores, nbanks=profile.nbanks)
    mh.ui = ui & 0x1F
    edges = record(mh)
    mh.apply(host.pin_owner_writes({p: core for p in range(32)}, profile=profile))
    mh.write(sim.A_POE, drive)
    mh.apply(writes)
    tx, rx = list(tx), []
    while tx and mh.tx_level(core) < mh.chip.fifo_depth:
        mh.push(core, tx.pop(0))
    t0 = mh.chip.cycle
    mh.start(1 << core)
    while mh.chip.cycle - t0 < cycles:
        mh.step()
        if tx and mh.tx_level(core) < mh.chip.fifo_depth:
            mh.push(core, tx.pop(0))
        if mh.chip.cores[core].rxf:
            rx += mh.pop_all(core)
    for p, ch in edges.items():             # keep the level at t0 and what came after
        before = [b for t, b in ch if t <= t0]
        edges[p] = [(0, before[-1])] + [(t - t0, b) for t, b in ch if t > t0]
    return mh, edges, rx, tx


def uart_bytes(changes, bit, end):
    """8N1 bytes on a pin: [(start clock, byte, stop bit seen)], sampling each
    bit at its middle. `changes` as simulate() returns, `bit` in clocks."""
    times = [t for t, _ in changes]
    level = lambda t: changes[bisect.bisect_right(times, t) - 1][1]
    out, free = [], 0
    for (t, b), (_, before) in zip(changes[1:], changes):
        if b or not before or t < free or t + 9.5 * bit > end:
            continue                        # not a start bit, or the frame runs past the end
        byte = sum(level(t + (1.5 + k) * bit) << k for k in range(8))
        out.append((t, byte, level(t + 9.5 * bit)))
        free = t + 9.5 * bit
    return out


def describe(changes, us):
    """One line about a pin's changes; `us` converts clocks to microseconds."""
    spans = [(b, t1 - t0) for (t0, b), (t1, _) in zip(changes[1:], changes[2:])]
    hi, lo = ({d for b, d in spans if b == v} for v in (1, 0))
    n = len(changes) - 1
    if len(hi) == 1 and len(lo) == 1:
        h, l = us(hi.pop()), us(lo.pop())
        return f"{n} changes, square wave: high {h:.3f} us, low {l:.3f} us ({1e6 / (h + l):.1f} Hz)"
    shown = ", ".join(f"{us(t):.3f}" for t, _ in changes[1:9])
    return f"{n} changes, starts {changes[0][1]}, changes at {shown}{', ...' if n > 8 else ''} us"


def main(argv=None):
    ap = argparse.ArgumentParser(prog="python -m pe.run", description=__doc__.split("\n")[0])
    export.add_program_args(ap)
    ap.add_argument("--clock", type=float, default=48e6, help="clock in Hz, for the times printed (default 48e6)")
    ap.add_argument("--cycles", type=int, default=48000, help="clocks to run (default 48000: 1 ms at 48 MHz)")
    ap.add_argument("--tx", action="append", default=[], help="a word for the TX FIFO (repeat for more)")
    ap.add_argument("--ui", default="0", help="value held on ui[4:0]")
    ap.add_argument("--drive", default="", help="uio pins to make outputs, e.g. uio0,uio1")
    ap.add_argument("--uart", action="append", default=[], help="PIN[,BAUD]: decode 8N1 on this pin (115200)")
    ap.add_argument("--vcd", help="write the pins that changed (and the --uart pins) to this VCD file")
    a = ap.parse_args(argv)
    prog, base, profile, kw, writes = export.program(ap, a)
    try:
        uarts = [(pin_number(u.split(",")[0]), float(u.split(",")[1]) if "," in u else 115200.0) for u in a.uart]
        drive = sum(1 << pin_number(p) for p in a.drive.split(",") if p)
        tx, ui = [int(w, 0) & sim.M32 for w in a.tx], int(a.ui, 0)
        if a.cycles < 1 or a.clock <= 0 or drive >> 8:
            raise ValueError("--cycles and --clock must be positive; --drive takes uio pins")
    except (ValueError, IndexError) as e:
        ap.error(str(e))
    mh, edges, rx, left = simulate(writes, a.core, profile, a.cycles, tx, ui, drive)
    us = lambda clocks: clocks * 1e6 / a.clock
    c = host.core_config(prog, **kw)["clkdiv"]
    print(f"{prog.name or a.file}: {len(prog.words)} words on core {a.core} at {base}, clock {a.clock / 1e6:g} MHz, "
          f"1 tick = {(c >> 8) + (c & 255) / 256:g} clocks")
    print(f"ran {a.cycles} clocks = {us(a.cycles):.3f} us")
    shown = [p for p in range(NPINS) if len(edges[p]) > 1 or p in [u for u, _ in uarts]]
    for p in shown:
        print(f"{pin_name(p)} (P{p}): {describe(edges[p], us)}")
    if not shown:
        print("no output pin changed")
    for p, baud in uarts:
        got = uart_bytes(edges[p], a.clock / baud, a.cycles)
        text = "".join(chr(b) if 32 <= b < 127 else "." for _, b, _ in got)
        bad = sum(not stop for _, _, stop in got)
        print(f"uart on {pin_name(p)}, {baud:g} baud 8N1: {len(got)} bytes: "
              f"{' '.join(f'{b:02x}' for _, b, _ in got)}  \"{text}\"" + (f"  ({bad} without a stop bit)" if bad else ""))
    print("rx fifo: " + (" ".join(f"{w:08x}" for w in rx) or "nothing pushed"))
    if left:
        print(f"tx fifo: {len(left)} of the --tx words were never taken")
    core = mh.chip.cores[a.core]
    state = "FAULT" if core.fault else "halted" if core.halted else "stalled" if core.stalled else "running"
    line = dict(prog.source_lines).get(core.pc - base, "?").split(";")[0].strip()
    print(f"core {a.core}: {state} at address {core.pc} (`{line}`)")
    if export.resolve_crc_writes(a):
        print(f"crc: {core.crc:08x}")
    if a.vcd:
        tr = sigrok.Trace()
        for t, p, b in sorted((t, p, b) for p in shown for t, b in edges[p]):
            tr.set(round(t * 1e12 / a.clock), pin_name(p), b)
        tr.end(round(a.cycles * 1e12 / a.clock))
        tr.write_vcd(a.vcd)
        print(f"wrote {a.vcd}: {', '.join(pin_name(p) for p in shown) or 'no pins'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
