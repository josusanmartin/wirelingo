"""Blind protocol test, round 2 (docs/blind2/): four protocols added in
firmware on the frozen RTL, here through the real SPI host port at a 48 MHz
project clock (20.834 ns, 48 MHz within the simulator's 1 ps).

  mb_    Modbus ASCII client     firmware/modbus_ascii.pasm   docs/blind2/modbus-ascii.md
  biss_  BiSS-C master, 2 cores  firmware/biss_c.pasm         docs/blind2/biss-c.md
  sirc_  Sony SIRC TX and RX     firmware/sirc.pasm           docs/blind2/sirc.md
  knx_   KNX TP1 bit-level node  firmware/knx_tp1.pasm        docs/blind2/knx-tp1.md

Each test loads the firmware over SPI, feeds its FIFO over SPI and runs the
pins-only far end of test/model/*_device.py, which reacts to the pads when
they change and drives back at the time its source says, not at a clock edge.
The sweeps are on the cycle model (test/model/test_blind2_*.py); these runs
are short and directed, a few milliseconds of simulated time each, so that
the file can also run on the gate-level netlist.

SIRC (45 ms per frame) and KNX TP1 (20 ms per exchange) run with their
dividers scaled down (60 and 13 times) and the far ends' times scaled the
same: the programs count ticks, so the pins do the same thing in ticks.
sirc_carrier_real_divider, the Modbus tests (115200 baud) and the BiSS-C
tests use the real dividers. The model tests cover the real KNX divider.

    make COCOTB_TEST_MODULES=test_blind2_b
    make COCOTB_TEST_MODULES=test_blind2_b COCOTB_TEST_FILTER=biss_
"""
import importlib.util
import pathlib
import sys

import cocotb
from cocotb.triggers import First, Timer, ValueChange
from cocotb.utils import get_sim_time

from pe import asm, host, sim

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "model"))
import biss_c_device as bd
import knx_tp1_device as kd
import modbus_ascii_device as mb
import sirc_device as sd

_spec = importlib.util.spec_from_file_location("pe_post_freeze", HERE / "test_post_freeze.py")
PF = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(PF)
T = PF.T
FW = HERE.parent / "firmware"
CLK = 20.834                              # ns
F_CLK = 48e6


def bits(v):
    """An integer from a logic value, with x/z read as 0."""
    s = str(v)
    return sum(1 << i for i, c in enumerate(reversed(s)) if c == "1")


def now():
    return get_sim_time(unit="ps") / 1000


class FarEnd:
    """Runs a device against the pads: feed(t_ns, uo) hands it the chip's
    outputs whenever they change, level(t_ns) is what it drives on ui[4:0],
    next_change(t_ns) says when it will change by itself."""

    def __init__(self, dut, spi, feed, level=None, next_change=None):
        self.dut, self.spi, self.feed, self.level, self.next_change = dut, spi, feed, level, next_change
        self.last = None
        self.task = cocotb.start_soon(self.run())

    async def run(self):
        d = self.dut
        while True:
            t = now()
            self.feed(t, bits(d.uo_out.value))
            if self.level:
                v = self.level(t)
                if v != self.last:
                    self.last = v
                    self.spi.set_low_inputs(v)
            trig = [ValueChange(d.uo_out)]
            nc = self.next_change(t) if self.next_change else None
            if nc is not None:
                trig.append(Timer(max(1, round((nc - t) * 1000)), unit="ps"))
            elif self.next_change:
                trig.append(Timer(5, unit="us"))    # the test may hand the device new work at any time
            await First(*trig)
            await Timer(1, unit="ps")       # let every pad of this edge settle

    def stop(self):
        self.task.cancel()


async def words_until(spi, core, done, limit=4000):
    """RX FIFO words of a core, read over SPI until done(words)."""
    words = []
    for _ in range(limit):
        words += await PF.drain(spi, core)
        if words and done(words):
            return words
    raise AssertionError(f"no reply over SPI: {[hex(w) for w in words]}")


# ------------------------------------------------------------------ Modbus ASCII

MB_TX, MB_DE, MB_RX = 8, 9, 16
MB_BAUD, MB_TB = 115200, 192


def mb_prog(**over):
    defs = {"TX": MB_TX, "DE": MB_DE, "RX": MB_RX, "TB": MB_TB, "PAR": 0, "RT_N": 4, "ICT_N": 4, "TO_T": 1000, **over}
    return asm.assemble((FW / "modbus_ascii.pasm").read_text(), defs)


async def mb_start(dut, dev):
    spi = await T.setup(dut, clock_ns=CLK)
    await spi.write(sim.A_POUT, [1 << MB_TX])          # TX idles high before the core runs
    spi.set_low_inputs(1)
    fe = FarEnd(dut, spi, lambda t, uo: dev.feed(t, uo & 1, (uo >> 1) & 1), dev.rx, dev.next_change)
    await T.run_program(spi, 0, mb_prog(), clkdiv=host.clkdiv_for(F_CLK, MB_TB * MB_BAUD))
    return spi, fe


async def mb_exchange(spi, request):
    await PF.push_all(spi, 0, mb.request_words(request))
    words = await words_until(spi, 0, lambda w: (w[-1] >> 7) & 1 and ((w[-1] >> 16) & 7) != mb.RESTART)
    return mb.Response(words)


@cocotb.test()
async def mb_read_register_115200(dut):
    """A request and its reply at 115200 baud: the far end decodes the request
    and judges its bit times against the 1 % a transmitter is allowed; the
    firmware checks the reply's LRC."""
    dev = mb.Server(baud=MB_BAUD, clock_ns=CLK)
    spi, fe = await mb_start(dut, dev)
    request = bytes([0x11, 3, 0, 4, 0, 1])
    resp = await mb_exchange(spi, request)
    fe.stop()
    assert not dev.errors, dev.errors
    assert dev.requests == [request]
    want = bytes([0x11, 3, 2]) + dev.reg[4].to_bytes(2, "big")
    assert resp.good and resp.why == 0 and resp.body == want, (resp.data.hex(), hex(resp.status))
    e = dev.tx_edges
    bit = MB_TB * (2 + 44 / 256) * CLK
    nbits = round((e[-1][0] - e[0][0]) / bit)
    measured = (e[-1][0] - e[0][0]) / nbits
    dut._log.info(f"Modbus ASCII: bit time {measured:.1f} ns on the wire (115200 baud is {1e9 / MB_BAUD:.1f}), "
                  f"worst edge {dev.seen['rate_error'] * 100:.3f} % off its start bit's grid")
    assert abs(measured - 1e9 / MB_BAUD) / (1e9 / MB_BAUD) < 0.002
    assert dev.seen["rate_error"] < mb.TX_RATE_TOL / 2


@cocotb.test()
async def mb_bad_lrc_is_reported(dut):
    """The far end sends one wrong LRC character: the end word must not say good."""
    dev = mb.Server(baud=MB_BAUD, clock_ns=CLK, fault="lrc")
    spi, fe = await mb_start(dut, dev)
    resp = await mb_exchange(spi, bytes([0x11, 3, 0, 4, 0, 1]))
    fe.stop()
    assert not dev.errors, dev.errors
    assert not resp.good and resp.why == 0 and resp.sum != 0, hex(resp.status)
    assert resp.data[:-1] == dev.replies[0]                  # the bytes themselves arrived


@cocotb.test()
async def mb_silence_is_reported(dut):
    """No reply, and a reply cut off in the middle: 'no response' and 'silence'
    after the (shortened) timeouts, and the core takes the next request."""
    dev = mb.Server(baud=MB_BAUD, clock_ns=CLK, fault="silent")
    spi, fe = await mb_start(dut, dev)
    resp = await mb_exchange(spi, bytes([0x11, 6, 0, 1, 0xAB, 0xCD]))
    assert resp.why == 1 and not resp.good and resp.data == b"" and dev.reg[1] == 0xABCD
    dev.fault = "cut"
    resp = await mb_exchange(spi, bytes([0x11, 3, 0, 1, 0, 1]))
    fe.stop()
    assert resp.why == 2 and not resp.good and resp.data == bytes([0x11, 3, 2, 0xAB])
    assert not dev.errors, dev.errors


# ------------------------------------------------------------------ BiSS-C

BISS_MA, BISS_SLO, BISS_GO, BISS_CDM = 8, 16, 0, 1
BISS_WAITS = {"TRDY": 2500, "TACK": 2500, "TBUSY": 2500, "TOUT": 3000}


async def biss_start(dut, dev, h=3):
    defs = {"SLO": BISS_SLO, "H": h, "GO": BISS_GO, "CDM": BISS_CDM, **BISS_WAITS}
    master, clock = asm.assemble_all((FW / "biss_c.pasm").read_text(), defs)
    spi = await T.setup(dut, clock_ns=CLK)
    await spi.write(sim.A_POUT, [1 << BISS_MA])        # MA idles high
    await spi.apply(host.pin_owner_writes({BISS_MA: 1}, profile=T.PROFILE))
    spi.set_low_inputs(1)
    fe = FarEnd(dut, spi, lambda t, uo: dev.feed(t, uo & 1), dev.slo, dev.next_change)
    await spi.write(sim.core_reg(0, sim.C_CRCCTRL), [bd.CRCCTRL])
    await T.run_program(spi, 1, clock, side_pins=BISS_MA)
    await T.run_program(spi, 0, master)
    return spi, fe


async def biss_cycle(spi, dev, cdm=0):
    n = dev.nbits
    await spi.write(sim.core_reg(0, sim.C_FIFO), [bd.cycle_word(n, cdm)], fixed=True)
    words = await words_until(spi, 0, lambda w: (w[0] & 0xFFFF) or len(w) == bd.cycle_words(n))
    return bd.Cycle(words, n, BISS_WAITS["TACK"], BISS_WAITS["TOUT"])


@cocotb.test()
async def biss_cycles_8mhz_with_line_delay(dut):
    """MA at 8 MHz (6 clocks), a 26-bit encoder 333.3 ns away (2.7 MA periods)
    whose bits are right only for 62.5 ns around their middle: positions,
    error and warning bits, CDM out and CDS in, the CRC."""
    cds = [1, 0, 1, 1]
    dev = bd.Encoder(delay_ns=333.3, eye_ns=62.5, clock_ns=CLK, cds=cds)
    spi, fe = await biss_start(dut, dev)
    for i, (pos, ne, nw, cdm) in enumerate([(0x2ABCDE5, 1, 1, 0), (0x1555555, 0, 1, 1), (0x3FFFFFF, 1, 0, 1),
                                            (0x0000001, 0, 0, 0)]):
        dev.position, dev.n_err, dev.n_warn = pos, ne, nw
        c = await biss_cycle(spi, dev, cdm)
        assert c.ok and c.crc_ok and not c.stuck, c.__dict__
        assert (c.position, c.n_err, c.n_warn, c.cds) == (pos, ne, nw, cds[i]), c.__dict__
    await PF.wait_ns(dut, 30e3, CLK)
    fe.stop()
    assert not dev.errors, dev.errors
    lo, hi = dev.seen["ma_period_ns"]
    dut._log.info(f"BiSS-C: MA period {lo:.3f} to {hi:.3f} ns, low {dev.seen['ma_low_ns']}, "
                  f"{dev.seen['extra_clocks']} clocks more than the frame, timeout read as "
                  f"{c.timeout_ticks * CLK / 1e3:.2f} us (the encoder's is 20)")
    assert abs(lo - 6 * CLK) < 0.01 and abs(hi - 6 * CLK) < 0.01
    assert dev.cdm == [0, 1, 1, 0]
    assert dev.seen["ready_to_start_ns"] > 0


@cocotb.test()
async def biss_faults_are_reported(dut):
    """A wrong CRC bit, then an encoder that does not answer, then a good cycle."""
    dev = bd.Encoder(delay_ns=41.0, clock_ns=CLK, fault="crc")
    spi, fe = await biss_start(dut, dev)
    dev.position = 0x1234567
    c = await biss_cycle(spi, dev)
    assert c.ok and not c.crc_ok and c.position == 0x1234567
    await PF.wait_ns(dut, 30e3, CLK)
    dev.fault = "no_ack"
    c = await biss_cycle(spi, dev)
    assert not c.ok and c.code == bd.NO_ACK
    await PF.wait_ns(dut, 30e3, CLK)
    dev.fault = None
    c = await biss_cycle(spi, dev)
    fe.stop()
    assert c.ok and c.crc_ok and c.position == 0x1234567


@cocotb.test()
async def biss_1mhz_36_bits(dut):
    """H = 24: 1 MHz, a 36-bit position (two data words), ACK held 5 clocks."""
    dev = bd.Encoder(nbits=36, delay_ns=777.0, ack_clocks=5, clock_ns=CLK)
    spi, fe = await biss_start(dut, dev, h=24)
    dev.position = 0xA5C3F0912
    c = await biss_cycle(spi, dev)
    await PF.wait_ns(dut, 30e3, CLK)
    fe.stop()
    assert c.ok and c.crc_ok and c.position == 0xA5C3F0912, c.__dict__
    assert not dev.errors, dev.errors
    assert all(abs(x - 48 * CLK) < 0.01 for x in dev.seen["ma_period_ns"])


# ------------------------------------------------------------------ Sony SIRC

SIRC_LED, SIRC_RXD = 8, 16
SIRC_FAST = 60


def sirc_prog(name, pin):
    return next(p for p in asm.assemble_all((FW / "sirc.pasm").read_text(), {"IR": pin}) if p.name == name)


@cocotb.test()
async def sirc_carrier_real_divider(dut):
    """CLKDIV 300: the start burst and the first two bits of a frame (5.7 ms), in
    nanoseconds: 40 kHz, 25 % duty, 96, 48 and 24 carrier periods, 0.6 ms spaces."""
    spi = await T.setup(dut, clock_ns=CLK)
    mon = sd.Monitor()
    fe = FarEnd(dut, spi, lambda t, uo: mon.feed(t, uo & 1))
    await T.run_program(spi, 0, sirc_prog("sirc_tx", SIRC_LED), clkdiv=sd.TX_CLKDIV << 8)
    await spi.write(sim.core_reg(0, sim.C_FIFO), [sd.tx_word(12, 0xA95)], fixed=True)
    await PF.wait_ns(dut, 5.7e6, CLK)
    fe.stop()
    bursts = mon.bursts()
    mon.frames()
    errors = [e for e in mon.errors if "a frame of" not in e]     # the run stops inside the frame
    assert not errors, errors
    s = mon.seen
    dut._log.info(f"SIRC: carrier {s['carrier_ns']} ns, duty {s['duty']}, bursts {[n for _, n in bursts]} cycles, "
                  f"spaces {s['space_ns']} ns")
    assert all(abs(x - 1200 * CLK) < 0.01 for x in s["carrier_ns"])      # 25.0008 us at this clock
    assert all(abs(x - 0.25) < 1e-3 for x in s["duty"])
    assert [n for _, n in bursts[:3]] == [96, 48, 24]
    assert all(abs(x - 600e3) < 100 for x in s["space_ns"])


@cocotb.test()
async def sirc_tx_to_rx_through_a_receiver_module(dut):
    """sirc_tx on core 0, a TSOP4840 model, sirc_rx on core 1, 60 times faster
    than life: a 12-bit frame sent twice, and a 20-bit one."""
    spi = await T.setup(dut, clock_ns=CLK)
    mon, tsop = sd.Monitor(SIRC_FAST), sd.Tsop(11.5, 80e3, SIRC_FAST)
    spi.set_low_inputs(1)

    def feed(t, uo):
        mon.feed(t, uo & 1)
        tsop.feed(t, uo & 1)

    fe = FarEnd(dut, spi, feed, tsop.out, tsop.next_change)
    await T.run_program(spi, 1, sirc_prog("sirc_rx", SIRC_RXD), clkdiv=(sd.RX_CLKDIV // SIRC_FAST) << 8)
    await T.run_program(spi, 0, sirc_prog("sirc_tx", SIRC_LED), clkdiv=(sd.TX_CLKDIV // SIRC_FAST) << 8)
    await spi.write(sim.core_reg(0, sim.C_FIFO), [sd.tx_word(12, 0x095, copies=2), sd.tx_word(20, 0xC0FFE)], fixed=True)
    words = await words_until(spi, 1, lambda w: len(w) == 3)
    fe.stop()
    assert [sd.rx_record(w) for w in words] == [(12, 0x095, 0), (12, 0x095, 0), (20, 0xC0FFE, 0)]
    frames = mon.frames()
    assert not mon.errors, mon.errors
    assert [(n, v) for _, n, v in frames] == [(12, 0x095), (12, 0x095), (20, 0xC0FFE)]
    gaps = [(b[0] - a[0]) / (CLK * (sd.TX_CLKDIV // SIRC_FAST)) for a, b in zip(frames, frames[1:])]
    dut._log.info(f"SIRC: frame starts {gaps} ticks apart (7200 ticks are 45 ms at the real divider)")
    assert [round(g) for g in gaps] == [7200, 7205]


@cocotb.test()
async def sirc_rx_reports_13_bits(dut):
    """A remote that sends 13 bits, then a good 15-bit frame."""
    spi = await T.setup(dut, clock_ns=CLK)
    rem = sd.Remote(SIRC_FAST)
    spi.set_low_inputs(1)
    fe = FarEnd(dut, spi, lambda t, uo: None, rem.out, rem.next_change)
    await T.run_program(spi, 1, sirc_prog("sirc_rx", SIRC_RXD), clkdiv=(sd.RX_CLKDIV // SIRC_FAST) << 8)
    t0 = now() + 50e3
    end = rem.frame(t0, 13, 0x1A95)
    rem.frame(end + 10e6 / SIRC_FAST, 15, 0x5A5A, rate=1.05, stretch_ns=-90e3)
    words = await words_until(spi, 1, lambda w: len(w) == 2)
    fe.stop()
    (n, _, flags), second = [sd.rx_record(w) for w in words]
    assert n == 13 and flags & sd.BAD_COUNT
    assert second == (15, 0x5A5A, 0)


# ------------------------------------------------------------------ KNX TP1

KNX_TX, KNX_RX = 8, 16
KNX_ME, KNX_PEER = 0x1105, 0x1201
KNX_DIV = round(kd.CLKDIV / 13 * 256)                    # 13 times faster than life: 8 + 3/256 clocks per tick


async def knx_start(dut):
    prog = asm.assemble((FW / "knx_tp1.pasm").read_text(), {"TX": KNX_TX, "RX": KNX_RX, **kd.address_defines(KNX_ME)})
    spi = await T.setup(dut, clock_ns=CLK)
    bus = kd.Bus(speed=kd.CLKDIV * 256 / KNX_DIV * (1000 / 48) / CLK, clock_ns=CLK)
    fe = FarEnd(dut, spi, lambda t, uo: bus.feed(t, uo & 1), bus.rx, bus.next_change)
    await spi.write(sim.core_reg(0, sim.C_CRCCTRL), [kd.CRCCTRL])
    await T.run_program(spi, 0, prog, clkdiv=KNX_DIV)
    return spi, bus, fe


async def knx_records(spi, n):
    words = await words_until(spi, 0, lambda w: sum(x & 0xFF == 0x80 for x in w) == n)
    recs, rest = kd.split_records(words)
    assert not rest
    return recs


@cocotb.test()
async def knx_send_and_be_acknowledged(dut):
    """A low-priority group write once the bus has been silent: pulse widths,
    the bit grid and the 13 bit times per character by the bus model, the
    check octet, our own frame read back, the peer's ACK reported."""
    spi, bus, fe = await knx_start(dut)
    peer = kd.Peer(bus, answer=kd.ACK)
    frame = kd.l_data(KNX_ME, 0x0901, [0x00, 0x81], group=True, priority=3)
    await PF.wait_ns(dut, 51 * bus.bit, CLK)
    t_push = now()
    await PF.push_all(spi, 0, kd.tx_words(frame))
    rec, = await knx_records(spi, 1)
    fe.stop()
    (start, octets), = bus.dut_frames()
    assert not bus.errors, bus.errors
    assert octets == frame + bytes([kd.check_octet(frame)])
    assert rec.octets == octets and rec.good() and rec.own and not rec.lost
    assert rec.acked and rec.ack == kd.ACK and not rec.we_answered and len(peer.answered) == 1
    k = bus.k
    dut._log.info(f"KNX TP1 (scaled back to real time): pulses {[round(x / 1e3, 2) for x in bus.seen['pulse_ns']]} us, "
                  f"bit starts {[round(x) for x in bus.seen['grid_ns']]} ns off the grid, characters "
                  f"{[round(x / 1e3, 1) for x in bus.seen['char_ns']]} us apart, start {(start - t_push) / bus.bit:.1f} "
                  f"bit times after the request")
    assert (start - t_push) / bus.bit >= 3.0                 # the 3 bit times more of low priority


@cocotb.test()
async def knx_receive_ack_then_nak(dut):
    """A frame for us is acknowledged 15 bit times after its last stop bit; the
    same frame with a wrong check octet gets NAK."""
    spi, bus, fe = await knx_start(dut)
    peer = kd.Peer(bus)
    frame = kd.l_data(KNX_PEER, KNX_ME, [0x00, 0x80, 0x5A])
    end1 = peer.send_at(now() + 5 * bus.bit, frame)
    r1, = await knx_records(spi, 1)
    end2 = peer.send_at(max(now(), end1 + 26 * bus.bit) + 55 * bus.bit, frame, bad_check=True)
    r2, = await knx_records(spi, 1)
    fe.stop()
    chars = bus.dut_chars()
    assert not bus.errors, bus.errors
    assert [c[1] for c in chars] == [kd.ACK, kd.NAK]
    after = [(chars[0][0] - end1) / bus.bit, (chars[1][0] - end2) / bus.bit]
    dut._log.info(f"KNX TP1: our acknowledge starts {after} bit times after the frame (15 asked)")
    assert all(abs(a - 15) * kd.BIT_NS < kd.PAUSE_TOL_NS for a in after), after
    assert r1.good() and r1.we_answered and r1.ack == kd.ACK and not r1.other and r1.octets == peer.sent[0]
    assert not r2.good() and r2.we_answered and r2.ack == kd.NAK


@cocotb.test()
async def knx_arbitration_lost(dut):
    """We and a peer start in the same bit time; its source address wins. We
    stop at the differing bit, receive its frame, acknowledge it (it is for
    us) and report LOST; the words of our frame are gone from the TX FIFO."""
    spi, bus, fe = await knx_start(dut)
    peer = kd.Peer(bus, start_skew_ns=3000.0)
    theirs = kd.l_data(0x1101, KNX_ME, [0x00, 0x80, 0x77], priority=3)
    ours = kd.l_data(KNX_ME, KNX_PEER, [0x00, 0x81, 1, 2, 3, 4, 5, 6, 7], priority=3)
    peer.send_with(theirs)
    await PF.wait_ns(dut, 51 * bus.bit, CLK)
    await PF.push_all(spi, 0, kd.tx_words(ours))
    rec, = await knx_records(spi, 1)
    fe.stop()
    assert not peer.lost
    assert rec.lost and rec.own and rec.octets == peer.sent[0] and rec.good()
    assert rec.we_answered and rec.ack == kd.ACK
    chars = bus.dut_chars()
    assert [c[1] for c in chars[:2]] == [ours[0], ours[1]] and len(chars) == 4 and chars[3][1] == kd.ACK
    assert (await spi.read(sim.core_reg(0, sim.C_STATUS)))[0] & 15 == 0
