"""Full-speed USB and 10BASE-T at one clock, at the same time (model).

USB needs exactly 48 MHz; the line unit's 10BASE-T needs 40 or 50. The
firmware-only Ethernet of docs/eth10-48.md runs at 48 MHz and does not use
the line unit, so the three cores of the 8x4 build can do this together:

  core 0  usb_enum, full speed, with the line unit (uio0/uio1): enumerates
          by itself, as test_usb_autonomous;
  core 1  eth10_48_rx: 10BASE-T receive on ui0, FCS checked in the engine;
  core 2  eth10_48_tx_fcs: 10BASE-T transmit on uo0/uo1, FCS from the engine.

The far ends are the existing models, unchanged: pe.usbfs.FsControlHost (a
host controller in continuous time with a frequency offset and jitter, SOF
every millisecond) and pe.ethsim.Wire (a Manchester sender on ui0 and an
edge-to-edge receiver on TD). The SPI host does nothing for USB; for
Ethernet it drains core 1's FIFO and feeds core 2's through quad SPI at
SCK = clk / 2, each transaction costing its real length (pe.usbfs.SpiService).

Evidence level: the cycle model. Nothing here has run on RTL or hardware.
"""
import pathlib
import random

from pe import asm, eth48, ethsim, host, sim, usb, usbenum
from pe.modelhost import ModelHost
from pe.profile import PKG3
from pe.usbfs import FsControlHost, SpiService
from test_eth10_48 import F_GO, RX, TD, frame, line_edges, words
from test_usb_autonomous import CFG, CONFIGURED, DEV, PROG, SHORT_RESET, enumerate_flow

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
RX_CORE, TX_CORE = 1, 2
IFG_CLOCKS = 461                     # 9.6 us


class Board:
    """The three programs loaded and started, the wire attached, and the SPI
    host's Ethernet service as a pe.usbfs.SpiService program."""

    def __init__(self):
        self.mh = mh = ModelHost(ncores=3, nbanks=3)
        mh.apply(usbenum.load_writes(PROG["full"], "full"))          # core 0, started
        mh.apply(host.pin_owner_writes({TD: TX_CORE, TD + 1: TX_CORE}, profile=PKG3))
        rx = asm.assemble((FW / "eth10_48_rx.pasm").read_text(), {"RX": RX})
        tx = asm.assemble((FW / "eth10_48_tx_fcs.pasm").read_text(), {"F_GO": F_GO})
        mh.apply(host.load_program(RX_CORE, rx, profile=PKG3, in_pins=RX))
        mh.apply(host.load_program(TX_CORE, tx, profile=PKG3, side_pins=TD))
        mh.apply(eth48.crc_writes(RX_CORE, eth48.RX_CRC) + eth48.crc_writes(TX_CORE, eth48.TX_CRC))
        mh.start((1 << RX_CORE) | (1 << TX_CORE))
        self.wire = ethsim.Wire(mh, eth48.CLOCK_HZ)
        mh.pull_up = 0b10
        mh.step(200)
        self.rx_words, self.to_send, self.sent_at, self.stop = [], [], [], False
        self.max_rx_level = 0

    def inbound(self, frames, first_ns, jitter=5.0, seed=0):
        """Schedule frames on ui0, 9.6 us apart, +-100 ppm alternating, with edge
        jitter; returns their (start, end) times in ns."""
        w, t, spans = self.wire, first_ns, []
        for i, raw in enumerate(frames):
            rng = random.Random(seed + i)
            e = line_edges(eth48.wire_bits(raw), t + rng.random() * w.clk, jitter, (100, -100)[i & 1], rng)
            w.edges = w.edges[w.i:] + e
            w.i = 0
            spans.append((e[0][0], e[-1][0]))
            t = e[-1][0] + ethsim.IFG_NS
        return spans

    def program(self, svc):
        """The host's Ethernet work: poll core 1's FIFO level and read that many
        words; queue the next outgoing frame on core 2 and keep its FIFO fed."""
        st_rx, fifo_rx = sim.core_reg(RX_CORE, sim.C_STATUS), sim.core_reg(RX_CORE, sim.C_FIFO)
        st_tx, fifo_tx = sim.core_reg(TX_CORE, sim.C_STATUS), sim.core_reg(TX_CORE, sim.C_FIFO)
        chip = self.mh.chip
        left, going, pushed, done_at = None, False, 0, -IFG_CLOCKS
        while not self.stop:
            level = ((yield from svc.read(st_rx))[0] >> 4) & 15
            self.max_rx_level = max(self.max_rx_level, level)
            if level:
                self.rx_words += yield from svc.read(fifo_rx, level)
            if left is None:
                if self.to_send and chip.cycle - done_at >= IFG_CLOCKS:
                    body = self.to_send.pop(0)[:-4]                    # the engine adds the FCS
                    left, going, pushed = words(body), False, 0
                    yield from svc.write(sim.core_reg(TX_CORE, sim.C_R0), [8 * len(body) - 1])
                continue
            if left:
                room = 8 - ((yield from svc.read(st_tx))[0] & 15)
                n = min(room, len(left), 16 - pushed if not going else 8)
                if n:
                    yield from svc.write(fifo_tx, left[:n])
                    left, pushed = left[n:], pushed + n
            if not going:
                if not left or pushed >= 16:
                    yield 16                                           # the TXF -> RXF moves
                    yield from svc.write(sim.A_FSET, [1 << F_GO])
                    going = True
                    self.sent_at.append(chip.cycle)
            elif not left and not (yield from svc.read(sim.A_FSET))[0] >> F_GO & 1:
                left, done_at = None, chip.cycle

    def records(self):
        return eth48.decode_records(self.rx_words)


def overlap(a, b):
    return max(0.0, min(a[1], b[1]) - max(a[0], b[0]))


def test_usb_enumeration_while_ethernet_frames_arrive_and_leave():
    """One 48 MHz clock, three cores, at once: a host controller enumerates the
    full-speed device twice (address 5; then a bus reset and address 42)
    while 10BASE-T frames arrive on ui0 and leave on uo0/uo1. The first
    enumeration fits inside one 1518-byte frame in each direction; the second
    runs through a train of 64-byte frames. Every USB transaction goes through
    first time, every Ethernet frame has a good FCS in both directions."""
    b = Board()
    mh, wire = b.mh, b.wire
    clk = wire.clk
    rx_frames = [frame(1518, seed=1)] + [frame(64 + i % 3, seed=10 + i) for i in range(12)] + [frame(1518, seed=2)]
    tx_frames = [frame(1518, seed=3)] + [frame(64 + i % 4, seed=30 + i) for i in range(10)] + [frame(600, seed=4)]
    b.to_send = list(tx_frames)
    rx_spans = b.inbound(rx_frames, wire.now_ns() + 2000)

    h = FsControlHost(mh, ipd_bits=2.0, ack_bits=2.0, ppm=2500, jitter_ns=3, seed=2)
    h.fs.service = svc = SpiService(b.program, sck=2)
    usb_spans = []

    h.fs.wait_until(rx_spans[0][0] + 150_000)            # both long frames are under way
    t = h.fs.now()
    enumerate_flow(h)
    usb_spans.append((t, h.fs.now()))
    assert usbenum.decode_state(mh.chip.flags, mh.chip.cores[0].r[3]) == CONFIGURED(5)

    h.fs.wait_until(rx_spans[1][0])                      # the 64-byte trains
    t = h.fs.now()
    h.bus_reset(**SHORT_RESET)
    enumerate_flow(h, addr=42, strings=False)
    assert h.control_read(42, bytes([0x80, 8, 0, 0, 0, 0, 1, 0])) == b"\x01"      # GET_CONFIGURATION
    usb_spans.append((t, h.fs.now()))

    h.fs.wait_until(rx_spans[-1][1] + 20_000)
    for _ in range(400_000):                             # until the last outgoing frame is done
        if not b.to_send and wire.open is None and sum(not x.pulse for x in wire.bursts) == len(tx_frames):
            break
        h.fs.wait_bits(40)
    b.stop = True
    h.fs.wait_bits(400)
    assert svc.done

    # USB: configured, every transaction first time, turnaround in spec, no bus fight
    assert usbenum.state(mh.read) == CONFIGURED(42)
    ack = usb.handshake(usb.PID_ACK)
    retried = [e for e in h.log if "error" in e or (e[0] in ("SETUP", "OUT") and e[-1] != ack)]
    assert not retried, retried
    assert all(2.0 <= x <= 6.5 for x in h.turnarounds) and not h.fs.collisions

    # Ethernet in: every frame, FCS good, checked by core 1
    assert b.records() == [(raw, True, 8 * len(raw)) for raw in rx_frames]
    # Ethernet out: every frame decoded from TD by pe.ethsim, FCS from core 2
    assert wire.frames() == tx_frames and not wire.both_high
    tx_spans = [(x.t0, x.t1) for x in wire.bursts if not x.pulse]

    # and they really overlapped
    first = usb_spans[0]
    assert rx_spans[0][0] < first[0] and first[1] < rx_spans[0][1], "enumeration 1 inside the inbound 1518-byte frame"
    assert tx_spans[0][0] < first[0] and first[1] < tx_spans[0][1], "enumeration 1 inside the outbound 1518-byte frame"
    second = usb_spans[1]
    n_rx = sum(1 for s in rx_spans if overlap(s, second) > 0)
    n_tx = sum(1 for s in tx_spans if overlap(s, second) > 0)
    assert n_rx >= 3 and n_tx >= 3
    busy = svc.busy / (mh.chip.cycle - 200)
    print(f"USB: enumeration 1 took {(first[1] - first[0]) / 1e3:.0f} us inside a 1518-byte frame each way; "
          f"enumeration 2 (bus reset, address 42) {(second[1] - second[0]) / 1e3:.0f} us across {n_rx} inbound and "
          f"{n_tx} outbound frames; {len(h.log)} transactions, turnaround {min(h.turnarounds):.2f}-"
          f"{max(h.turnarounds):.2f} bit times")
    print(f"Ethernet: {len(rx_frames)} frames in, {len(tx_frames)} out, all FCS good; the SPI host was in a "
          f"transaction {100 * busy:.0f} % of the time (quad, SCK = clk/2); RX FIFO peak {b.max_rx_level} of 8")
    assert b.max_rx_level < 8


def test_the_three_programs_share_nothing():
    """What makes the combination legal: the line unit and flags 0..5 belong to
    usb_enum, flag 7 to the Ethernet transmitter, and the pins are disjoint."""
    usb_flags = set(usbenum.FLAGS.values())
    assert F_GO not in usb_flags and usb_flags == set(range(6))
    rx = (FW / "eth10_48_rx.pasm").read_text()
    tx = (FW / "eth10_48_tx_fcs.pasm").read_text()
    code = lambda text: [ln.split(";")[0] for ln in text.splitlines()]
    assert not any("line" in ln.split() or "flag" in ln.split() for ln in code(rx))
    assert not any(" line" in ln for ln in code(tx))
    assert len(DEV) == 18 and CFG[1] == 2
