#!/usr/bin/env python3
"""10BASE-T between the 3-core chip RTL in the KV260's fabric and a Linux laptop
(docs/kv260-3core-bench.md). Steps in bench_run.py's runner (hw_day.py's rules: a typed
phrase before any pin, only the step's pins, every pin off on every exit, the
fabric guard before /dev/mem, one process):

    sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py list
    sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py show eth-tx
    sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py run eth-tx [--frames 600] [--seconds 120] [--save tx.json]
    sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py run eth-rx [--rounds 30] [--start-wait 20] [--save rx.json]
    sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py off
    python3 fpga/kv260/host/bench_eth.py run eth-tx --model --frames 3      # the cycle model, anywhere

Each `run` prints the wiring and takes the step's typed phrase (or `--confirm
PHRASE`, given by the orchestrator only on the author's word that the bench matches
`show`) before any pin is enabled. eth-rx needs eth-tx PASSed first (the link
and the pair), within bench_run.MAX_AGE_S.

eth-tx  firmware/eth10_tx_fcs on core 0 (v0.3: the FCS from the engine's 32-bit CRC
        tap, CRCCTRL 0x00AF1DB7, POLY_HI 0x04C1), TD+ = uo0 on J2 silkscreen 1 and
        TD- = uo1 on silkscreen 3, side-set. Normal link pulses all the time; after
        3 s, --frames broadcasts over --seconds, each 60 bytes from CHIP_MAC with
        ethertype 0x88B5 and the payload tx_frame(n) gives (sequence n in ASCII):
        the host gives DA .. payload, the chip appends the FCS. The laptop
        captures them (eth_laptop.py recipe, then check).
eth-rx  core 1 keeps the laptop's link up with eth10_tx_fcs's link pulses (no
        frames); core 0 runs firmware/eth10_rx_fcs (FCS checked in the engine,
        trailer bit 0 = FCS good; 50 MHz only) on ui0 from J2 silkscreen 7
        through the resistor-only receive divider. While the laptop sends
        (eth_laptop.py send), each round restarts core 0 and takes one blind quad
        READ_FIXED burst of its RX FIFO in the fabric (4096 words, one every 1.6 us
        of the 2.4 us a 24-bit word takes: none lost, no Python in the loop), as
        hw_day.py's rx. An empty FIFO reads 0, so zero words are dropped: the
        laptop's frames have no zero 24-bit word. Records with a good FCS and the
        laptop's layout are kept; --save writes them for `eth_laptop.py compare`.
        It waits --start-wait seconds after the link pulses start, for the laptop's
        `send` (which refuses until it has carrier), then reads the pad's duty.

--model runs a step on the cycle model (3 cores, 50 MHz) with pe.ethsim.Wire as
the laptop's port: TX frames decoded with their FCS checked, RX frames sent on
ui0. Long waits are cut short there (model time), so its output is not timing.

App: protoemu3c12ma (3 cores, 50 MHz, 12 mA PMOD pins; fabric_guard.APP_DRIVE).
The 4 mA apps are refused for both steps: the line through 220 ohm already asks
about 5 mA of a pin (an estimate, docs/hardware-day.md's drive table). 40 MHz
gives exact 50 ns half cells but can't run eth10_rx_fcs; 50 MHz uses CLKDIV 1.25
(40 / 60 ns half cells).

Evidence level: RTL in FPGA fabric (3.3 V LVCMOS33 pads), not silicon and not
the IHP pads.
"""
import binascii
import json
import pathlib
import struct
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import bench_run  # noqa: E402
from bench_run import Step  # noqa: E402

UO0, UO1, UI0 = 8, 9, 16                  # TT pin numbers in pe_spim.Spim.pmod()
CHIP_MAC = "02:57:4c:00:00:02"
ETHERTYPE = 0x88B5
F_GO = 0
TX_CRC = (0x00AF1DB7, 0x04C1)             # pe.isa.crcctrl(0x04C11DB7, 32, out_tap=1)
RX_CRC = (0x009F1DB7, 0x04C1)             # pe.isa.crcctrl(0x04C11DB7, 32, in_tap=1)
LINECFG_ETH = 0x4005                      # EN | CODE Manchester | RX_EN (hw_day's)
TX_TAG = b"WIRELINGO 3C ETH "             # eth_laptop.TX_TAG
APPS = ("protoemu3c12ma",)


def k():
    """The board libraries (the Kria's checkout): postfreeze_demo's rig helpers."""
    from types import SimpleNamespace
    import postfreeze_demo as pfd
    from postfreeze2_demo import rd
    from pe import host, sim
    return SimpleNamespace(pfd=pfd, rd=rd, host=host, sim=sim, FIFO=pfd.FIFO, STATUS=pfd.STATUS)


def need(cond, msg):
    if not cond:
        raise RuntimeError(msg)


def tx_divider(f_clk):
    """CLKDIV for 4 ticks a bit: 1 at 40 MHz, 1.25 at 50 (8.8 fixed point)."""
    d = {40e6: 1 << 8, 50e6: 320}.get(f_clk)
    need(d is not None, f"10BASE-T TX needs 40 or 50 MHz, not {f_clk / 1e6:g}")
    return d


def tx_frame(n):
    """60 bytes, no FCS (the chip appends it): broadcast from CHIP_MAC, ethertype
    0x88B5, payload TX_TAG + the sequence number, padded with dots."""
    body = b"\xff" * 6 + bytes.fromhex(CHIP_MAC.replace(":", "")) + struct.pack(">H", ETHERTYPE)
    return body + (TX_TAG + b"%04d " % (n % 10000)).ljust(46, b".")


def crc_writes(sim, core, ctrl):
    return [(sim.core_reg(core, sim.C_CRCCTRL), ctrl[0]), (sim.core_reg(core, sim.C_POLY_HI), ctrl[1])]


def tx_load(rig, kk, core):
    """eth10_tx_fcs on `core`, side-set from uo0 (TD+ uo0, TD- uo1), its CRC set up."""
    kk.pfd.load(rig, core, kk.pfd.fw("eth10_tx_fcs", F_GO=F_GO), side_pins=UO0, clkdiv=tx_divider(rig.f_clk))
    for a, v in crc_writes(kk.sim, core, TX_CRC):
        rig.write(a, v)


def tx_send(rig, kk, core, frame):
    """DA .. payload, at most 64 bytes (the joined TX FIFO's 16 words): R0 = bits - 1,
    the words, F_GO. The chip sends preamble, SFD, the frame and its FCS."""
    need(len(frame) <= 64, "tx_send: a longer frame would need streaming")
    b = frame + bytes(-len(frame) & 3)
    w = [int.from_bytes(b[i:i + 4], "little") for i in range(0, len(b), 4)]
    rig.write(kk.sim.core_reg(core, kk.sim.C_R0), 8 * len(frame) - 1)
    rig.write(kk.FIFO(core), w[:8], fixed=True)
    nap(rig, 1e-5)
    rig.write(kk.FIFO(core), w[8:], fixed=True)
    rig.write(kk.sim.A_FSET, 1 << F_GO)


def tx_wait(rig, kk, polls=500):
    for _ in range(polls):
        if not rig.read(kk.sim.A_FSET) & (1 << F_GO):
            return
        nap(rig, 1e-4)
    raise RuntimeError("eth10_tx_fcs didn't finish the frame")


def nap(rig, s):
    if getattr(rig, "model", False):
        rig.wait(s)
    else:
        time.sleep(s)


def ctrl(rig, sim, mask):
    """Start the cores in mask (enable + restart)."""
    rig.write(sim.A_CTRL, mask | (mask << 8))
    if getattr(rig, "model", False):
        rig.wait(1e-6)


def act_eth_tx(ctx):
    """Link pulses all the time; --frames broadcasts evenly over --seconds."""
    frames, seconds = int(ctx.params.get("frames", 600)), float(ctx.params.get("seconds", 120))
    sleep = ctx.rig.sleep
    rig, kk = ctx.rig, k()
    kk.pfd.setup(rig, owners={UO0: 0, UO1: 0})
    tx_load(rig, kk, 0)
    ctx.spim.pmod({0: UO0, 1: UO1})
    ctrl(rig, kk.sim, 0b001)
    ctx.say(f"eth10_tx_fcs on core 0 at {rig.f_clk / 1e6:g} MHz (CLKDIV {tx_divider(rig.f_clk) / 256:g}); "
            f"link pulses on. First frame in 3 s, then {frames} over {seconds:g} s; Ctrl-C ends it.")
    sleep(3)
    t0 = rig.now()
    for n in range(frames):
        tx_send(rig, kk, 0, tx_frame(n))
        tx_wait(rig, kk)
        sleep(max(0.0, t0 + (n + 1) * seconds / frames - rig.now()))
    ctx.say(f"{frames} frames sent (sequence 0..{frames - 1}); on the laptop: "
            f"python3 eth_laptop.py check eth-capture.pcap --expect {frames}")
    res = {"frames": frames, "seconds": seconds, "clkdiv": tx_divider(rig.f_clk)}
    wire = getattr(rig, "wire", None)
    if wire is None:
        return True, res
    rig.wait(2e-4)                                    # --model: the Wire is the laptop's NIC
    got = wire.frames()
    want = [tx_frame(n) + struct.pack("<I", binascii.crc32(tx_frame(n))) for n in range(frames)]
    res.update(decoded=len(got), link_pulses=len(wire.pulse_bursts()), both_high=wire.both_high)
    ctx.say(f"[model] the Wire decoded {len(got)} frames with a good FCS, equal to the frames + zlib's FCS: "
            f"{got == want}; {len(wire.pulse_bursts())} link pulses; TD+ and TD- both high {wire.both_high} clocks")
    return got == want and not wire.both_high, res


# ---------------------------------------------------------------- receive

def rx_line(rig, sim, rxp):
    rig.write(sim.A_LINEDIV, 5 << 16)                 # 5 clocks a bit: 50 MHz
    rig.write(sim.A_LINEPINS, rxp << 8)
    rig.write(sim.A_LINECFG, LINECFG_ETH)


def rx_load(rig, kk, rxp):
    """eth10_rx_fcs on core 0 with the line unit on rxp, its CRC set up (IN tap)."""
    kk.pfd.load(rig, 0, kk.pfd.fw("eth10_rx_fcs"), clkdiv=1 << 8)
    for a, v in crc_writes(kk.sim, 0, RX_CRC):
        rig.write(a, v)
    rx_line(rig, kk.sim, rxp)


def rx_records(words):
    """eth10_rx_fcs's records from a blind burst (zero words dropped first: an empty
    FIFO): [(frame bytes, FCS good, bits)]. Data words hold 24 line bits in [31:8],
    the first in bit 8; a record ends with a trailer word, [31:16] = bits, [0] =
    FCS good, low byte nonzero; a final partial word holds its bits at the top."""
    out, data = [], []
    for w in words:
        if not w:
            continue
        if w & 0xFF:
            n = w >> 16
            full, rem = divmod(n, 24)
            if len(data) != full + (1 if rem else 0):
                out.append((None, False, n))          # words lost or a record cut by the burst's start
                data = []
                continue
            bits = []
            for d in data[:full]:
                bits += [(d >> (8 + i)) & 1 for i in range(24)]
            if rem:
                bits += [(data[full] >> (32 - rem + i)) & 1 for i in range(rem)]
            fr = bytes(sum(b << j for j, b in enumerate(bits[8 * i:8 * i + 8])) for i in range(len(bits) // 8))
            out.append((fr, bool(w & 1), n))
            data = []
        else:
            data.append(w)
    return out


def laptop_frame(fr):
    """The layout eth_laptop.py send uses (62 bytes + FCS), and the FCS right by zlib too."""
    return (fr is not None and len(fr) == 66 and fr[6:12] == bytes.fromhex("02574c000001")
            and fr[12:14] == struct.pack(">H", ETHERTYPE) and fr[62:] == struct.pack("<I", binascii.crc32(fr[:62])))


def burst_div(f_clk):
    """SCK divider for a quad burst read every ~1.6 us (8 SCK a word): faster than
    a 24-bit word fills (2.4 us), so no data word is overwritten unread."""
    return max(1, round(f_clk * 1.6e-6 / 8))


def act_eth_rx(ctx):
    rounds, start_wait = int(ctx.params.get("rounds", 30)), float(ctx.params.get("start_wait", 20))
    sleep = ctx.rig.sleep
    rig, kk = ctx.rig, k()
    need(rig.f_clk == 50e6, f"eth10_rx_fcs needs 50 MHz (5 clocks a bit), not {rig.f_clk / 1e6:g}")
    kk.pfd.setup(rig, owners={UO0: 1, UO1: 1})
    rx_load(rig, kk, UI0)
    tx_load(rig, kk, 1)                               # link pulses only: no F_GO
    ctx.spim.pmod({0: UO0, 1: UO1, 3: UI0})
    ctrl(rig, kk.sim, 0b011)
    ctx.say(f"link pulses on (core 1). Start eth_laptop.py send on the laptop now: {start_wait:g} s until "
            f"the bursts")
    sleep(start_wait)
    high = sum((ctx.spim.pmod_in() >> 3) & 1 for _ in range(2000)) / 2000
    ctx.say(f"the pad reads high {100 * high:.1f} % of the time (a few percent is right: about 53 us of frame "
            f"in every 1000 us)")
    need(high < 0.5, "the pad sits high: the divider is wrong, or the input trips below its idle level")
    div = burst_div(rig.f_clk)
    kept, other, short = [], 0, 0
    for _ in range(rounds):
        rig.write(kk.sim.A_LINECFG, 0)
        rig.write(kk.sim.A_CTRL, 0b011 | (1 << 8) | (1 << 16))   # core 0 restarted, its FIFOs cleared
        rx_line(rig, kk.sim, UI0)
        for fr, good, n in rx_records(rig.burst(0, 4096, div, True)):
            if fr is None or n <= 64:
                short += 1
            elif good and laptop_frame(fr):
                kept.append(fr)
            else:
                other += 1
    ctx.say(f"{rounds} bursts: {len(kept)} laptop frames with a good FCS (engine and zlib), {other} other "
            f"records (bad FCS or other bytes), {short} cut or short. With --save FILE: on the laptop, "
            f"python3 eth_laptop.py compare FILE eth-capture.pcap")
    res = {"good": len(kept), "other": other, "short": short, "rounds": rounds, "high": high,
           "frames": [{"hex": fr.hex(), "fcs_good": True} for fr in kept]}
    return len(kept) >= 10, res


# ---------------------------------------------------------------- the steps

NO_POE = ("Any switch, router, wall socket or PoE injector: this cable goes to the laptop's port (or its "
          "USB-Ethernet adapter) and nowhere else. 48 V PoE would destroy the pins",
          "The laptop's Wi-Fi and its other networks: only the test interface, out of NetworkManager")
CHECKS = ("The RJ45 breakout has integrated 10/100 magnetics; its datasheet names the chip-side pins of "
          "the channel to cable pins 3/6 and of the one to cable pins 1/2, and their centre taps",
          "Every PMOD pin off (`off`, or pmod_state.py shows PMOD0/1 = 00000000) while wiring")
TX_WIRES = (("J2 silkscreen 1 (uo0, TD+)", "220 ohm, then 100 nF, to the + pin of the channel to cable 3/6"),
            ("J2 silkscreen 3 (uo1, TD-)", "220 ohm, then 100 nF, to the - pin of that channel"),
            ("that channel's centre tap", "unconnected (never 3.3 V)"),
            ("J2 GND (silkscreen 9 or 10: the one the meter showed)", "the breakout's shield/LED ground, if its "
             "datasheet asks; nothing else needs it (the laptop's side is isolated)"),
            ("Patch cable, last", "breakout to the laptop's port, nothing else"))
RX_WIRES = TX_WIRES[:3] + (
    ("RX- of the channel to cable 1/2", "J2 GND (the measured pin)"),
    ("RX+ of that channel", "1 kohm to the pad node"),
    ("the pad node", "1 kohm to J2 silkscreen 11 (3.3 V) and 1 kohm to J2 GND"),
    ("the pad node", "J2 silkscreen 7 (ui0, RX in)"),
    ("across RX+ and RX-", "110 ohm (2 x 220 ohm in parallel)"),
    ("that channel's centre tap", "unconnected"),
    ("Patch cable, last", "breakout to the laptop's port, nothing else"))

STEPS = [
    Step("eth-tx", "10BASE-T TX to a laptop: link pulses, broadcasts with the chip's FCS", apps=APPS,
         pins={0: {UO0}, 1: {UO1}}, action="eth_tx", phrase="not poe wired eth-tx", checks=CHECKS,
         wires=TX_WIRES, off=NO_POE + ("J2 silkscreen 5, 7, 2, 4, 6, 8: nothing",),
         host=("python3 eth_laptop.py recipe --iface IF     # then run its commands, tcpdump last",
               "python3 eth_laptop.py check eth-capture.pcap --expect 600     # after this step"),
         ok="ethtool: 10Mb/s, Half, link detected; check: at least 99 % of the frames, payloads right, no FCS wrong; "
            "the NIC's error counters unchanged",
         fail="no link: the second 220 ohm in parallel on each line (110 ohm); still none: the channel's pins. "
              "Link but no frames: a bad FCS is dropped silently unless rx-fcs/rx-all are on"),
    Step("eth-rx", "10BASE-T RX from a laptop, resistor-only divider (may fail: then send-only)", apps=APPS,
         pins={0: {UO0}, 1: {UO1}, 3: {UI0}}, action="eth_rx", needs=("eth-tx",),
         phrase="not poe pin risk accepted wired eth-rx", checks=CHECKS + (
             "The divider's weak points (docs/hardware-day.md, step rx): the idle pad sits above the usual VIL, "
             "a high below the usual VIH; this attempt is allowed to fail",),
         wires=RX_WIRES, off=NO_POE + ("J2 silkscreen 5, 2, 4, 6, 8: nothing",),
         host=("sudo python3 eth_laptop.py send --iface IF --seconds 120 --gap-us 1000    # once the link is up",
               "python3 eth_laptop.py compare rx.json eth-capture.pcap     # after this step, with its --save"),
         ok="at least 10 laptop frames with a good FCS, equal byte for byte to the laptop's capture",
         fail="the pad sits high, or only short records: stop. The comparator front end of docs/eth10-receiver.md "
              "is the real answer"),
]
PARAMS = (("frames", int, 600, "eth-tx: frames to send"),
          ("seconds", float, 120.0, "eth-tx: over this many seconds"),
          ("rounds", int, 30, "eth-rx: bursts"),
          ("start_wait", float, 20.0, "eth-rx: seconds from the link pulses to the first burst"))


# ---------------------------------------------------------------- --model

class EthModelRig:
    """A bench_eth step on the cycle model: postfreeze_demo.ModelRig at 50 MHz on the
    3-core chip, pe.ethsim.Wire as the laptop's port (TD decoded with the FCS
    checked; frames sent on ui0), the PMOD map recorded. Waits longer than 50 us
    are cut to 50 us (model time). eth-rx: each burst first queues `per_burst` of
    eth_laptop's frames on the Wire, then reads a quarter of the burst (the same
    cadence, a shorter run)."""

    model = True

    def __init__(self, f_clk=50e6, per_burst=6):
        import postfreeze_demo as pfd
        from pe import ethsim
        from pe.modelhost import ModelHost
        self.base = pfd.ModelRig(f_clk)
        real = ModelHost.__init__.__defaults__
        try:
            ModelHost.__init__.__defaults__ = (256, 8, 3, 3)
            self.base.model_clock(f_clk)
        finally:
            ModelHost.__init__.__defaults__ = real
        self.mh = self.base.mh
        self.wire = ethsim.Wire(self.mh, f_clk, td_pin=UO0)
        self.f_clk = self.f_meas = self.f_nominal = f_clk
        self.ident = {"rtl_rev": "model", "clk_div": round(1200e6 / f_clk), "build_utc": "-", "digest": "-",
                      "dirty": False}
        self.spim = _MapSpim()
        self.per_burst, self.seq, self.sent = per_burst, 0, []

    def __getattr__(self, name):
        if name == "base":
            raise AttributeError(name)
        return getattr(self.base, name)

    def now(self):
        return self.mh.chip.cycle / self.f_clk

    def sleep(self, s):
        self.base.wait(min(s, 5e-5))

    def idle(self):
        self.mh.step(32)

    def burst(self, core, n, div, quad):
        import eth_laptop
        for _ in range(self.per_burst):
            body = eth_laptop.rx_frame(self.seq)
            self.sent.append(body)
            self.wire.send(body + eth_laptop.fcs(body))
            self.seq += 1
        return self.base.burst(core, max(1, n // 4), div, quad)

    def close(self):
        from pe import sim
        self.base.write(sim.A_CTRL, 0b111 << 16)
        for a in (sim.A_OD, sim.A_POUT, sim.A_POE, sim.A_SYNCBYP):
            self.base.write(a, 0)
        self.spim.pmod({})


class _MapSpim:
    """pe_spim's PMOD map on the model: recorded; the pads read low."""

    def __init__(self):
        self.history = []

    def pmod(self, mapping):
        self.history.append({p: t for p, t in mapping.items() if t is not None})

    def pmod_in(self):
        return 0


def model_rig(step, f_clk, params):
    if f_clk != 50e6:
        raise bench_run.Refused("bench_eth's model runs at 50 MHz (protoemu3c12ma's clock)")
    return EthModelRig(f_clk)


def main(argv=None):
    return bench_run.main(argv, STEPS, sys.modules[__name__], __doc__, model_rig=model_rig, params=PARAMS,
                          model_app="protoemu3c12ma")


if __name__ == "__main__":
    sys.exit(main())
