"""10BASE-T in firmware at the 48 MHz clock, on the RTL (docs/eth10-48.md).

The 3-core build at a 20.834 ns clock, everything through the real host port
(quad SPI at SCK = clk/2) and the pads. The firmware is firmware/eth10_48_*.pasm;
frames, the sender's edges and the schedule checker are the model tests'
(test/model/test_eth10_48.py, pe.eth48), the TD decoder is pe.ethsim's.

  test_tx_schedule_rtl      both transmitters on uo0/uo1, compared with the
                            schedule clock by clock and decoded edge to edge
  test_loopback_rtl         eth10_48_tx_fcs on core 2 to eth10_48_rx on core 1
                            over virtual pins, 64 to 1518 bytes
  test_usb_and_ethernet_rtl full-speed USB enumeration on core 0 (line unit)
                            while frames arrive on ui0 (core 1) and leave on
                            uo0/uo1 (core 2), all at the one clock

    make COCOTB_TEST_MODULES=test_eth10_48 SIM_BUILD=sim_build/test_eth10_48

RTL simulation with ideal edges: no gate delays, no analog front end.
"""
import importlib.util
import pathlib
import random

import cocotb
from cocotb.task import bridge
from cocotb.triggers import ClockCycles, RisingEdge, Timer
from cocotb.utils import get_sim_time

from pe import asm, eth48, ethsim, host, sim
import test as base
from test_eth_stack_rtl import TdLog

HERE = pathlib.Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("model_eth10_48", HERE / "model" / "test_eth10_48.py")
M = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(M)

FW = HERE.parent / "firmware"
CLK = 20.834                         # 48 MHz within the simulator's 1 ps
RX_CORE, TX_CORE = 1, 2
IFG_NS = ethsim.IFG_NS


def now():
    return get_sim_time(unit="ns")


async def bring_up(dut):
    assert base.NCORES == 3, "the 3-core build (the Makefile's default for TB=top)"
    await base.setup(dut, CLK)
    spi = base.QuadSpi(dut, period=2 * CLK, cs_setup=2 * CLK, cs_hold=3 * CLK, cs_gap=8 * CLK)
    await spi.write(sim.A_HOSTCFG, [1])
    assert await spi.qxfer(0x43, sim.A_ID, nread=1) == [base.BUILD_ID]
    return spi


async def apply(spi, writes):
    for a, d in host.coalesce(writes):
        await spi.qxfer(0x42, a, words=d)


async def load(spi, core, name, defines, crc=None, **pins):
    prog = asm.assemble((FW / f"{name}.pasm").read_text(), defines)
    await apply(spi, host.load_program(core, prog, profile=base.PROFILE, **pins))
    if crc:
        await apply(spi, eth48.crc_writes(core, crc))


async def start(spi, mask, enabled=0):
    await apply(spi, host.start_writes(mask, enabled))


class Service:
    """The SPI host's Ethernet work, as the model test's: poll the receive
    core's FIFO level and read that many words; queue the next outgoing frame
    on the transmit core and keep its FIFO fed."""

    def __init__(self, spi, tx_fcs=True):
        self.spi, self.tx_fcs = spi, tx_fcs
        self.rx_words, self.to_send, self.sent = [], [], 0
        self.stop = self.finished = False
        self.rx, self.max_level, self.on_go = True, 0, None

    async def run(self):
        q = self.spi
        st_rx, fifo_rx = sim.core_reg(RX_CORE, sim.C_STATUS), sim.core_reg(RX_CORE, sim.C_FIFO)
        st_tx, fifo_tx = sim.core_reg(TX_CORE, sim.C_STATUS), sim.core_reg(TX_CORE, sim.C_FIFO)
        left, going, pushed, done_at = None, False, 0, -IFG_NS
        while not self.stop:
            if self.rx:
                level = ((await q.qxfer(0x43, st_rx, nread=1))[0] >> 4) & 15
                self.max_level = max(self.max_level, level)
                if level:
                    self.rx_words += await q.qxfer(0x4B, fifo_rx, nread=level)
            if left is None:
                if self.to_send and now() - done_at >= IFG_NS:
                    raw = self.to_send.pop(0)
                    data = raw[:-4] if self.tx_fcs else b"\x55" * 7 + b"\xd5" + raw
                    left, going, pushed = M.words(data), False, 0
                    await q.qxfer(0x42, sim.core_reg(TX_CORE, sim.C_R0), words=[8 * len(data) - 1])
                elif not self.rx:
                    await ClockCycles(q.dut.clk, 20)
                continue
            if left:
                room = 8 - ((await q.qxfer(0x43, st_tx, nread=1))[0] & 15)
                n = min(room, len(left), 16 - pushed if not going else 8)
                if n:
                    await q.qxfer(0x4A, fifo_tx, words=left[:n])
                    left, pushed = left[n:], pushed + n
            if not going:
                if not left or pushed >= 16:
                    await ClockCycles(q.dut.clk, 16)             # the TXF -> RXF moves
                    if self.on_go:
                        self.on_go()
                    await q.qxfer(0x42, sim.A_FSET, words=[1 << M.F_GO])
                    going = True
            elif not left and not (await q.qxfer(0x43, sim.A_FSET, nread=1))[0] >> M.F_GO & 1:
                left, done_at = None, now()
                self.sent += 1
        self.finished = True

    async def end(self, dut):
        self.stop = True
        while not self.finished:
            await ClockCycles(dut.clk, 20)

    def records(self):
        return eth48.decode_records(self.rx_words)


async def far_end(spi, frames, start_ns, jitter=5.0, seed=0, spans=None):
    """Frames on ui0, 9.6 us apart, +-100 ppm alternating, with edge jitter."""
    t = start_ns
    for i, raw in enumerate(frames):
        rng = random.Random(seed + i)
        edges = M.line_edges(eth48.wire_bits(raw), t + rng.random() * CLK, jitter, (100, -100)[i & 1], rng)
        if spans is not None:
            spans.append((edges[0][0], edges[-1][0]))
        for te, lv in edges:
            dt = round((te - now()) * 1000)
            if dt > 0:
                await Timer(dt, unit="ps")
            spi._set(0, lv)
        t = edges[-1][0] + IFG_NS


def decoded(td):
    """Every finished burst on TD, decoded edge to edge by pe.ethsim."""
    out = []
    for b in td.frames():
        bits, _ = ethsim.manchester_decode(b.edges)
        raw = ethsim.frame_from_bits(bits)
        assert raw is not None, "preamble and SFD"
        assert 250 <= b.edges[-1][0] - b.edges[-2][0] <= 350, "TP_IDL"
        out.append(raw)
    return out


@cocotb.test()
async def test_tx_schedule_rtl(dut):
    """eth10_48_tx (preamble and FCS from the host) and eth10_48_tx_fcs (both from
    the core) on uo0/uo1: every clock of each frame equals the 2/3-clock
    schedule, TP_IDL is 13 clocks, and pe.ethsim's receiver decodes the bursts.
    64 to 68 bytes put the last bit and the FCS handoff on every phase."""
    spi = await bring_up(dut)
    td = TdLog(dut)
    await apply(spi, host.pin_owner_writes({M.TD: TX_CORE, M.TD + 1: TX_CORE}, profile=base.PROFILE))
    sent = []
    for fcs in (False, True):
        await spi.qxfer(0x42, sim.A_CTRL, words=[0])
        await load(spi, TX_CORE, "eth10_48_tx_fcs" if fcs else "eth10_48_tx", {"F_GO": M.F_GO},
                   crc=eth48.TX_CRC if fcs else None, side_pins=M.TD)
        await start(spi, 1 << TX_CORE)
        await ClockCycles(dut.clk, 100)                        # past the first link pulse
        svc = Service(spi, tx_fcs=fcs)
        svc.rx = False
        trace, tracing = [], [False]

        async def sample():
            while True:
                await RisingEdge(dut.clk)
                if tracing[0]:
                    trace.append(int(dut.uo_out.value) & 3)
        sampler = cocotb.start_soon(sample())
        task = cocotb.start_soon(svc.run())
        for n in range(64, 69):
            raw = M.frame(n, seed=n + 10 * fcs)
            del trace[:]
            svc.on_go = lambda: tracing.__setitem__(0, True)
            svc.to_send.append(raw)
            want = svc.sent + 1
            while svc.sent < want:
                await ClockCycles(dut.clk, 50)
            await ClockCycles(dut.clk, 60)
            tracing[0] = False
            eth48.check_tx(list(trace), raw, eth48.TP_IDL_CLOCKS)
            sent.append(raw)
        await svc.end(dut)
        sampler.cancel()
    await ClockCycles(dut.clk, 60)
    assert decoded(td) == sent
    td.check_flips()
    dut._log.info("10 frames, 64 to 68 bytes, on the schedule clock by clock; FCS from the host and from the engine")


@cocotb.test()
async def test_loopback_rtl(dut):
    """eth10_48_tx_fcs on core 2 to eth10_48_rx on core 1 over virtual pins v0/v1
    at one 48 MHz clock, with core 0 stopped and the line unit off: 64, 65, 66,
    67, 300 and 1518 bytes, the FCS made and checked in the engine, the host
    feeding one core and draining the other through quad SPI."""
    spi = await bring_up(dut)
    td = TdLog(dut)
    await apply(spi, host.pin_owner_writes({M.VTD: TX_CORE, M.VTD + 1: TX_CORE}, profile=base.PROFILE))
    await load(spi, TX_CORE, "eth10_48_tx_fcs", {"F_GO": M.F_GO}, crc=eth48.TX_CRC, side_pins=M.VTD)
    await load(spi, RX_CORE, "eth10_48_rx", {"RX": M.VTD}, crc=eth48.RX_CRC, in_pins=M.VTD)
    await start(spi, (1 << TX_CORE) | (1 << RX_CORE))
    await ClockCycles(dut.clk, 100)
    svc = Service(spi)
    frames = [M.frame(n, seed=n) for n in (64, 65, 66, 67, 300, 1518, 64)]
    svc.to_send = list(frames)
    task = cocotb.start_soon(svc.run())
    t0 = now()
    while svc.sent < len(frames) or sum(1 for w in svc.rx_words if w & 0xFF) < len(frames):
        await ClockCycles(dut.clk, 200)
        assert now() - t0 < 6e6, "loopback did not finish"
    await svc.end(dut)
    assert svc.records() == [(raw, True, 8 * len(raw)) for raw in frames]
    assert svc.max_level < 8 and not td.bursts
    assert await spi.qxfer(0x43, sim.A_LINESTAT, nread=1) == [0]
    dut._log.info("%d frames core 2 -> core 1, all FCS good; RX FIFO peak %d of 8", len(frames), svc.max_level)


@cocotb.test()
async def test_usb_and_ethernet_rtl(dut):
    """One 48 MHz clock, three cores: usb_enum (full speed, the line unit) on
    core 0 is enumerated twice by the host controller model, bit-exact on the
    pads, while eth10_48_rx on core 1 receives frames from ui0 (asynchronous
    edges, +-5 ns jitter, +-100 ppm) and eth10_48_tx_fcs on core 2 sends
    frames on uo0/uo1. The first enumeration lies inside a 1518-byte frame in
    each direction."""
    from pe import usb, usbdev, usbenum
    from pe.usbhost import Stall
    DEV, CFG = usbdev.DEVICE_DESC, usbdev.CONFIG_DESC
    spi = await bring_up(dut)
    td = TdLog(dut)
    dut.pull_up.value = 0b10                                   # the device's pull-up on D+: J
    await apply(spi, usbenum.load_writes(usbenum.assemble("full"), "full", start=False))
    await apply(spi, host.pin_owner_writes({M.TD: TX_CORE, M.TD + 1: TX_CORE}, profile=base.PROFILE))
    await load(spi, TX_CORE, "eth10_48_tx_fcs", {"F_GO": M.F_GO}, crc=eth48.TX_CRC, side_pins=M.TD)
    await load(spi, RX_CORE, "eth10_48_rx", {"RX": M.RX}, crc=eth48.RX_CRC, in_pins=M.RX)
    await start(spi, 0b111)
    await ClockCycles(dut.clk, 200)

    rx_frames = [M.frame(1518, seed=1)] + [M.frame(64 + i % 3, seed=10 + i) for i in range(9)]
    tx_frames = [M.frame(1518, seed=3)] + [M.frame(64 + i % 4, seed=30 + i) for i in range(7)]
    svc = Service(spi)
    svc.to_send = list(tx_frames)
    rx_spans = []
    cocotb.start_soon(svc.run())
    far = cocotb.start_soon(far_end(spi, rx_frames, now() + 2000, spans=rx_spans))

    h = base.rtl_control_host(dut, bit=4, keepalive=False)

    def enumerate_(addr, strings):
        assert h.get_descriptor(0, 1, 8) == DEV[:8]
        h.control_write(0, bytes([0x00, 5, addr, 0, 0, 0, 0, 0]))
        assert h.get_descriptor(addr, 1, 18) == DEV
        assert h.get_descriptor(addr, 2, 9) == CFG[:9]
        assert h.get_descriptor(addr, 2, CFG[2]) == CFG
        if strings:
            try:
                h.get_descriptor(addr, 3, 255)
                raise AssertionError("string descriptor not STALLed")
            except Stall:
                pass
        h.control_write(addr, bytes([0x00, 9, 1, 0, 0, 0, 0, 0]))
        assert h.control_read(addr, bytes([0x80, 0, 0, 0, 0, 0, 2, 0])) == b"\0\0"

    def second():
        h.bus_reset(cycles=48 * 50, recovery=48 * 200)
        enumerate_(42, False)
        assert h.control_read(42, bytes([0x80, 8, 0, 0, 0, 0, 1, 0])) == b"\x01"

    usb_spans = []
    await Timer(250_000, unit="ns")                            # both long frames are under way
    t = now()
    await bridge(lambda: enumerate_(5, True))()
    usb_spans.append((t, now()))
    while len(rx_spans) < 2 or now() < rx_spans[1][0]:          # the 64-byte trains
        await ClockCycles(dut.clk, 100)
    t = now()
    await bridge(second)()
    usb_spans.append((t, now()))

    await far
    t0 = now()
    while svc.sent < len(tx_frames) or sum(1 for w in svc.rx_words if w & 0xFF) < len(rx_frames):
        await ClockCycles(dut.clk, 200)
        assert now() - t0 < 3e6, "Ethernet did not finish"
    await svc.end(dut)
    await ClockCycles(dut.clk, 60)

    st = usbenum.decode_state((await spi.qxfer(0x43, sim.A_FSET, nread=1))[0],
                              (await spi.qxfer(0x43, sim.core_reg(0, sim.C_R0 + 3), nread=1))[0])
    assert st == dict(address=42, configured=True, pending_address=False, stalled=False), st
    ack = usb.handshake(usb.PID_ACK)
    retried = [e for e in h.log if "error" in e or (e[0] in ("SETUP", "OUT") and e[-1] != ack)]
    assert not retried, retried
    assert all(2.0 <= x <= 6.5 for x in h.turnarounds), (min(h.turnarounds), max(h.turnarounds))

    assert svc.records() == [(raw, True, 8 * len(raw)) for raw in rx_frames]
    assert decoded(td) == tx_frames
    td.check_flips()
    tx_spans = [(b.t0, b.t1) for b in td.frames()]
    first, second_ = usb_spans
    assert rx_spans[0][0] < first[0] and first[1] < rx_spans[0][1], (rx_spans[0], first)
    assert tx_spans[0][0] < first[0] and first[1] < tx_spans[0][1], (tx_spans[0], first)
    over = lambda spans: sum(1 for a, b in spans if min(b, second_[1]) > max(a, second_[0]))
    assert over(rx_spans) >= 3 and over(tx_spans) >= 3
    dut._log.info("USB enumerated twice (%d transactions, turnaround %.2f-%.2f bit times; %.0f us inside a "
                  "1518-byte frame each way, then %.0f us across %d inbound and %d outbound frames); Ethernet "
                  "%d frames in and %d out, all FCS good; RX FIFO peak %d of 8",
                  len(h.log), min(h.turnarounds), max(h.turnarounds), (first[1] - first[0]) / 1e3,
                  (second_[1] - second_[0]) / 1e3, over(rx_spans), over(tx_spans),
                  len(rx_frames), len(tx_frames), svc.max_level)
    assert svc.max_level < 8
