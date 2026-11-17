#!/usr/bin/env python3
"""10BASE-T between the 3-core chip RTL in the KV260's fabric and a Linux laptop
(bench plan, demo 2). Steps in bench_run.py's runner (hw_day.py's rules: a typed
phrase before any pin, only the step's pins, every pin off on every exit, the
fabric guard before /dev/mem, one process):

    sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py list
    sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py show eth-tx
    sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py run eth-tx [--frames 600] [--seconds 120]
    sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py run eth-rx [--rounds 30] [--save rx.json]
    sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py off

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


def act_eth_tx(ctx, frames=600, seconds=120.0, sleep=time.sleep):
    """Link pulses all the time; `frames` broadcasts evenly over `seconds`."""
    rig, kk = ctx.rig, k()
    kk.pfd.setup(rig, owners={UO0: 0, UO1: 0})
    tx_load(rig, kk, 0)
    ctx.spim.pmod({0: UO0, 1: UO1})
    ctrl(rig, kk.sim, 0b001)
    ctx.say(f"eth10_tx_fcs on core 0 at {rig.f_clk / 1e6:g} MHz (CLKDIV {tx_divider(rig.f_clk) / 256:g}); "
            f"link pulses on. First frame in 3 s, then {frames} over {seconds:g} s; Ctrl-C ends it.")
    sleep(3)
    t0 = time.monotonic()
    for n in range(frames):
        tx_send(rig, kk, 0, tx_frame(n))
        tx_wait(rig, kk)
        sleep(max(0.0, t0 + (n + 1) * seconds / frames - time.monotonic()))
    ctx.say(f"{frames} frames sent (sequence 0..{frames - 1}); on the laptop: "
            f"python3 eth_laptop.py check eth-capture.pcap --expect {frames}")
    return {"frames": frames}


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


def act_eth_rx(ctx, rounds=30, save=None, sleep=time.sleep):
    rig, kk = ctx.rig, k()
    need(rig.f_clk == 50e6, f"eth10_rx_fcs needs 50 MHz (5 clocks a bit), not {rig.f_clk / 1e6:g}")
    kk.pfd.setup(rig, owners={UO0: 1, UO1: 1})
    rx_load(rig, kk, UI0)
    tx_load(rig, kk, 1)                               # link pulses only: no F_GO
    ctx.spim.pmod({0: UO0, 1: UO1, 3: UI0})
    ctrl(rig, kk.sim, 0b011)
    ctx.say("link pulses on (core 1); waiting 3 s for the laptop's link. Start eth_laptop.py send now")
    sleep(3)
    ctx.ask("With eth_laptop.py send running on the laptop, press Enter")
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
            f"records (bad FCS or other bytes), {short} cut or short")
    if save:
        pathlib.Path(save).write_text(json.dumps(
            {"frames": [{"hex": fr.hex(), "fcs_good": True} for fr in kept], "other": other, "short": short,
             "rounds": rounds, "f_clk": rig.f_clk}, indent=1) + "\n")
        ctx.say(f"saved to {save}: on the laptop, python3 eth_laptop.py compare {pathlib.Path(save).name} "
                f"eth-capture.pcap")
    need(len(kept) >= 10, "fewer than 10 good frames")
    return {"good": len(kept), "other": other, "short": short}
