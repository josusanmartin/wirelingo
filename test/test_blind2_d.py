"""Blind protocol test, round 2, group d (docs/blind2/): firmware added on the
frozen RTL for MAX6675, nRF24L01+ SPI framing, a PROFIBUS FDL master and a
HART master, on the RTL through the real SPI host port.

Each test loads firmware over SPI, feeds its FIFO over SPI and runs a
pins-only far end written from the public datasheet or specification
(test/model/*_device.py). The far ends react to value changes of the pads and
drive back at the nanosecond their tables say, not at a clock edge.

The chip clock is 48 MHz (20.834 ns, the nearest the simulator's 1 ps step
allows) in every test. Tests are short: a few milliseconds of simulated time at
most. Where a protocol's real frame lasts longer (a MAX6675 conversion is
0.22 s, a HART frame 0.1 s), the docstring says what was shortened and how.

    make COCOTB_TEST_MODULES=test_blind2_d
    make COCOTB_TEST_MODULES=test_blind2_d COCOTB_TEST_FILTER=max_
"""
import importlib.util
import pathlib
import sys

import cocotb
from cocotb.triggers import ClockCycles, First, Timer, ValueChange
from cocotb.utils import get_sim_time

from pe import asm, host, sim

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "model"))
import max6675_device as mx
import nrf24_device as nrf
import profibus_device as pb
import hart_device as hd

_spec = importlib.util.spec_from_file_location("pe_top_tests_b2d", HERE / "test.py")
T = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(T)
FW = HERE.parent / "firmware"
CLK = 20.834                      # ns: 48 MHz within the simulator's 1 ps


def bits(v):
    """An integer from a logic value, with x/z read as 0."""
    s = str(v)
    return sum(1 << i for i, c in enumerate(reversed(s)) if c == "1")


def now():
    return get_sim_time(unit="ps") / 1000


class FarEnd:
    """Runs a device against the pads. `look(t_ns, uo, uio_out, uio_oe)` hands
    it the levels the chip drives; `act(t_ns)` lets it drive the chip's inputs
    (through spi.set_low_inputs or T.EXT); `next_change(t_ns)` says when it
    wants to act again without a pad change."""

    def __init__(self, dut, look, act, next_change):
        self.dut, self.look, self.act, self.next_change = dut, look, act, next_change
        self.task = cocotb.start_soon(self.run())

    async def run(self):
        d = self.dut
        while True:
            t = now()
            self.look(t, bits(d.uo_out.value), bits(d.uio_out.value), bits(d.uio_oe.value))
            self.act(t)
            trig = [ValueChange(d.uo_out), ValueChange(d.uio_out), ValueChange(d.uio_oe)]
            nc = self.next_change(t)
            if nc is not None:
                trig.append(Timer(max(1, round((nc - t) * 1000)), unit="ps"))
            await First(*trig)
            await Timer(1, unit="ps")   # let every pad of this edge settle

    def stop(self):
        self.task.cancel()


class Inputs:
    """ui[4:0] as the far ends drive them, written only when a bit changes."""

    def __init__(self, spi, value=0):
        self.spi, self.v = spi, value
        spi.set_low_inputs(value)

    def set(self, bit, level):
        v = (self.v & ~(1 << bit)) | (int(level) << bit)
        if v != self.v:
            self.v = v
            self.spi.set_low_inputs(v)


async def replies(dut, spi, n, core=0, limit=4000):
    """n words from a core's RX FIFO, polling STATUS over SPI."""
    st_addr, fifo = sim.core_reg(core, sim.C_STATUS), sim.core_reg(core, sim.C_FIFO)
    out = []
    for _ in range(limit):
        st = (await spi.read(st_addr))[0]
        k = min((st >> 4) & 15, n - len(out))
        if k:
            out += await spi.read(fifo, k, fixed=True)
            if len(out) == n:
                return out
        else:
            await ClockCycles(dut.clk, 40)
    raise AssertionError(f"{len(out)} of {n} replies over SPI")


async def push(spi, core, words):
    """Push words into a core's TX FIFO, waiting for room (8 deep)."""
    fifo, words = sim.core_reg(core, sim.C_FIFO), list(words)
    while words:
        st = (await spi.read(sim.core_reg(core, sim.C_STATUS)))[0]
        room = 8 - (st & 15)
        if room:
            await spi.write(fifo, words[:room], fixed=True)
            words = words[room:]


# ------------------------------------------------------------------ MAX6675

MX_CS, MX_SCK, MX_SO = 8, 9, 16       # uo0, uo1, ui0
MX_CONV = 30                          # (30 + 1) * 64 ticks = 248 us, in place of the shipped 240 ms
MX_NO_DEVICE, MX_OPEN = 1 << 16, 1 << 18


async def mx_start(dut, dev, pull=1):
    spi = await T.setup(dut, clock_ns=CLK)
    ins = Inputs(spi, pull)

    def look(t, uo, uio_out, uio_oe):
        dev.feed(t, uo & 1, (uo >> 1) & 1)

    def act(t):
        v, oe = dev.drive(t)
        ins.set(0, v if oe else pull)

    fe = FarEnd(dut, look, act, dev.next_change)
    prog = asm.assemble((FW / "max6675.pasm").read_text(), {"CS": MX_CS, "CONV": MX_CONV})
    await T.run_program(spi, 0, prog, side_pins=MX_SCK, in_pins=MX_SO, clkdiv=6 << 8)
    return spi, fe


async def mx_read(dut, spi):
    await spi.write(sim.core_reg(0, sim.C_FIFO), [1], fixed=True)
    return (await replies(dut, spi, 1))[0]


@cocotb.test()
async def max_read_and_figures(dut):
    """Readings, the open-thermocouple bit, and the smallest figures the far
    end saw at the pads against the datasheet's limits. The conversion wait is
    shortened to 248 us (CONV 30) and the far end's conversion time with it:
    the 0.22 s wait at the shipped CONV is a model test."""
    dev = mx.Max6675(t_conv=(MX_CONV + 1) * 64 * 6 * CLK)
    spi, fe = await mx_start(dut, dev)
    for temp in (0x000, 0xABC, 0xFFF):
        dev.temp = temp
        w = await mx_read(dut, spi)
        assert w >> 16 == 0 and (w >> 3) & 0xFFF == temp, hex(w)
    dev.open_tc = True
    w = await mx_read(dut, spi)
    assert w & MX_OPEN and w & 4 and not w & MX_NO_DEVICE, hex(w)
    fe.stop()
    assert not dev.errors, dev.errors
    assert all(fresh and n == 16 for _, _, fresh, n in dev.reads) and len(dev.reads) == 4
    s = dev.seen
    dut._log.info(f"MAX6675: smallest figures at the pads, ns: {s}")
    assert s["tCSS"] >= mx.T_CSS and s["tCH"] >= mx.T_CH and s["tCL"] >= mx.T_CL and s["period"] >= mx.T_PERIOD
    clocks = {k: round(v / CLK, 2) for k, v in s.items()}
    assert (clocks["tCSS"], clocks["tCH"], clocks["tCL"], clocks["period"]) == (18, 12, 12, 24), clocks
    assert s["cs_high"] >= dev.t_conv


@cocotb.test()
async def max_sample_point(dut):
    """SO is read 10 clocks (208 ns) after the SCK fall's pad edge: a far end
    whose data is valid 200 ns after the fall reads right, one at 215 ns does
    not. The datasheet's maximum is 100 ns."""
    dev = mx.Max6675(t_conv=(MX_CONV + 1) * 64 * 6 * CLK)
    dev.temp = 0xA5A
    spi, fe = await mx_start(dut, dev)
    for t_do, good in ((200.0, True), (215.0, False)):
        dev.t_do = t_do
        w = await mx_read(dut, spi)
        assert ((w >> 3) & 0xFFF == 0xA5A) == good, (t_do, hex(w))
    fe.stop()


@cocotb.test()
async def max_no_device(dut):
    """Nothing drives SO and a pull-up holds it: the reply says no device."""
    dev = mx.Max6675(present=False)
    spi, fe = await mx_start(dut, dev, pull=1)
    w = await mx_read(dut, spi)
    fe.stop()
    assert w & 0xFFFF == 0xFFFF and w & MX_NO_DEVICE, hex(w)


# ------------------------------------------------------------------ nRF24L01+

NRF_CSN, NRF_SCK, NRF_MOSI, NRF_CE, NRF_MISO, NRF_IRQ = 8, 9, 10, 11, 16, 17   # uo0..uo3, ui0, ui1
NRF_TICK = 2 * CLK


async def nrf_start(dut, dev, ito=0, pull=1):
    spi = await T.setup(dut, clock_ns=CLK)
    ins = Inputs(spi, pull | 2)
    await spi.write(sim.A_POUT, [1 << NRF_CSN])           # CSN high before the core runs

    def look(t, uo, uio_out, uio_oe):
        dev.feed(t, uo & 1, (uo >> 1) & 1, (uo >> 2) & 1, (uo >> 3) & 1)

    def act(t):
        v, oe = dev.drive(t)
        ins.set(0, v if oe else pull)
        ins.set(1, dev.irq(t))

    fe = FarEnd(dut, look, act, dev.next_change)
    prog = asm.assemble((FW / "nrf24_spi.pasm").read_text(),
                        {"CSN": NRF_CSN, "CE": NRF_CE, "IRQ": NRF_IRQ, "ITO": ito})
    await T.run_program(spi, 0, prog, side_pins=NRF_SCK, in_pins=NRF_MISO, out_pins=(NRF_MOSI, 1), clkdiv=2 << 8)
    return spi, fe


async def nrf_cmd(dut, spi, c, data=b"", read=0, flags=0):
    await push(spi, 0, nrf.op(c, data, read, flags))
    return nrf.unpack(await replies(dut, spi, nrf.nwords(read)), read)


@cocotb.test()
async def nrf_registers_and_figures(dut):
    """Register writes and reads (one and five bytes), STATUS on the command
    byte, and the smallest SPI figures the far end saw against Table 22."""
    dev = nrf.Nrf24()
    spi, fe = await nrf_start(dut, dev)
    assert await nrf_cmd(dut, spi, nrf.NOP) == (0x0E, b"")
    assert await nrf_cmd(dut, spi, nrf.R_REGISTER | nrf.CONFIG, read=1) == (0x0E, b"\x08")
    addr = bytes([0x11, 0x22, 0x33, 0x44, 0x55])
    words = nrf.op(nrf.W_REGISTER | nrf.TX_ADDR, addr) + nrf.op(nrf.R_REGISTER | nrf.TX_ADDR, read=5) \
        + nrf.op(nrf.W_REGISTER | 0x05, b"\x4c") + nrf.op(nrf.R_REGISTER | 0x05, read=1)
    await push(spi, 0, words)                              # one burst: the frames run back to back
    got = await replies(dut, spi, 1 + 3 + 1 + 2)
    assert nrf.unpack(got[1:4], 5) == (0x0E, addr) and nrf.unpack(got[5:7], 1) == (0x0E, b"\x4c")
    fe.stop()
    assert bytes(dev.reg5[nrf.TX_ADDR]) == addr and dev.reg[0x05] == 0x4C
    assert not dev.errors, dev.errors
    s = dev.seen
    dut._log.info(f"nRF24: smallest SPI figures at the pads, ns: { {k: round(v, 1) for k, v in s.items()} }")
    assert s["Tcl"] >= nrf.T_CL and s["Tch"] >= nrf.T_CH and s["period"] >= nrf.T_PERIOD
    assert s["Tdc"] >= nrf.T_DC and s["Tdh"] >= nrf.T_DH and s["Tcc"] >= nrf.T_CC and s["Tcch"] >= nrf.T_CCH
    assert s["Tcwh"] >= nrf.T_CWH
    ticks = {k: round(v / NRF_TICK, 2) for k, v in s.items()}
    assert ticks == {"Tcc": 6, "Tdc": 3, "Tch": 2, "Tcl": 3, "period": 5, "Tdh": 2, "Tcch": 2, "Tcwh": 14}, ticks


@cocotb.test()
async def nrf_transmit_ce_pulse_irq(dut):
    """A whole transmission queued in one burst: payload with a CE pulse, a NOP
    behind an IRQ wait, the STATUS write that clears TX_DS. The far end sends
    only for a CE pulse of 10 us or more."""
    dev = nrf.Nrf24(t_air=150_000.0)
    spi, fe = await nrf_start(dut, dev, ito=1)
    await nrf_cmd(dut, spi, nrf.W_REGISTER | nrf.CONFIG, b"\x0a")
    p = bytes(range(0x40, 0x4B))                           # 11 bytes: a last word of 3
    await push(spi, 0, nrf.op(nrf.W_TX_PAYLOAD, p, flags=nrf.CE_PULSE) + nrf.op(nrf.NOP, flags=nrf.WAIT_IRQ)
               + nrf.op(nrf.W_REGISTER | nrf.STATUS, bytes([nrf.TX_DS])) + nrf.op(nrf.NOP))
    st = await replies(dut, spi, 4)
    fe.stop()
    assert st[0] == 0x0E and st[1] == 0x0E | nrf.TX_DS and st[3] == 0x0E, [hex(x) for x in st]
    assert [x[1] for x in dev.sent] == [p]
    dut._log.info(f"nRF24: CE pulse {dev.ce_pulses[0] / 1e3:.2f} us (Thce >= 10 us)")
    assert round(dev.ce_pulses[0] / NRF_TICK, 2) == 260 and dev.ce_pulses[0] >= nrf.T_HCE
    assert not dev.errors, dev.errors


@cocotb.test()
async def nrf_receive_on_irq(dut):
    """PRX: CE left high; a payload read queued behind an IRQ wait runs when
    the far end's IRQ falls, with no host round trip. Then MISO's sample point:
    a far end with Tcd 80 ns reads right, one with 90 ns does not (maximum in
    Table 22: 55 ns)."""
    dev = nrf.Nrf24()
    spi, fe = await nrf_start(dut, dev, ito=1)
    await nrf_cmd(dut, spi, nrf.W_REGISTER | nrf.RX_PW_P0, b"\x06")
    await nrf_cmd(dut, spi, nrf.W_REGISTER | nrf.CONFIG, b"\x0b", flags=nrf.CE_HIGH)
    await push(spi, 0, nrf.op(nrf.R_RX_PAYLOAD, read=6, flags=nrf.WAIT_IRQ))
    await ClockCycles(dut.clk, 3000)
    assert (await spi.read(sim.core_reg(0, sim.C_STATUS)))[0] >> 4 & 15 == 0
    assert bits(dut.uo_out.value) >> 3 & 1 == 1            # CE high: listening
    dev.deliver(b"hello!", pipe=1)
    t_irq = now()
    fe.act(t_irq)
    st, data = nrf.unpack(await replies(dut, spi, 3), 6)
    assert data == b"hello!" and st & nrf.RX_DR and (st >> 1) & 7 == 1, (hex(st), data)
    csn = [f[0] for f in dev.frames if f[1] == nrf.R_RX_PAYLOAD]
    dut._log.info(f"nRF24: IRQ low to the read's CSN low {csn[0] - t_irq:.0f} ns")
    assert csn[0] - t_irq <= 7 * NRF_TICK
    await nrf_cmd(dut, spi, nrf.W_REGISTER | nrf.STATUS, bytes([nrf.RX_DR]), flags=nrf.CE_LOW)
    assert not dev.errors, dev.errors
    for t_cd, good in ((80.0, True), (90.0, False)):
        dev.t_cd = t_cd
        got = (await nrf_cmd(dut, spi, nrf.R_REGISTER | nrf.RX_ADDR_P0 + 1, read=5))[1]
        assert (got == b"\xc2" * 5) == good, (t_cd, got)
    fe.stop()


@cocotb.test()
async def nrf_irq_timeout_and_no_device(dut):
    """IRQ never falls: after 65536 ticks (2.73 ms, ITO 0) the reply is the
    time-out word and nothing was sent. Then a missing radio: MISO pulled up,
    STATUS reads 0xFF and the reply says no device."""
    dev = nrf.Nrf24()
    spi, fe = await nrf_start(dut, dev)
    await push(spi, 0, nrf.op(nrf.R_RX_PAYLOAD, read=4, flags=nrf.WAIT_IRQ))
    t0 = now()
    assert await replies(dut, spi, 1) == [nrf.IRQ_TIMEOUT]
    assert now() - t0 >= 65536 * NRF_TICK and not dev.frames
    dev.present = False
    fe.act(now())
    assert await nrf_cmd(dut, spi, nrf.NOP) == (0xFF | nrf.NO_DEVICE, b"")
    fe.stop()


# ------------------------------------------------------------------ PROFIBUS FDL

PB_TX, PB_DE, PB_RX = 8, 9, 16        # uo0, uo1, ui0
PB_ADDR, PB_MASTER = 5, 2


def pb_echo(p):
    if p["kind"] == "SD1":
        return pb.sd1(p["sa"], p["da"], 0x00)
    if p["kind"] == "SD3":
        return pb.sd3(p["sa"], p["da"], 0x08, bytes((b + 1) & 255 for b in p["du"]))
    return pb.sd2(p["sa"], p["da"], 0x08, p["du"][::-1])


async def pb_start(dut, st, clkdiv=1 << 8, tsl_bits=300):
    spi = await T.setup(dut, clock_ns=CLK)
    ins = Inputs(spi, 1)
    await spi.write(sim.A_POUT, [1 << PB_TX])             # TX idles high
    await spi.write(sim.core_reg(0, sim.C_CRCCTRL), [pb.CRCCTRL])

    def look(t, uo, uio_out, uio_oe):
        st.feed(t, uo & 1, (uo >> 1) & 1)

    def act(t):
        ins.set(0, st.bus(t))

    fe = FarEnd(dut, look, act, st.next_change)
    prog = asm.assemble((FW / "profibus_fdl.pasm").read_text(), pb.defines(tsl_bits=tsl_bits))
    await T.run_program(spi, 0, prog, clkdiv=clkdiv)
    return spi, fe


async def pb_cycle(dut, spi, frame, expect=True):
    """One message cycle over SPI: the request in one burst, wait for the DONE
    flag, read the RX FIFO to its end. (status word, the answer's characters)."""
    words = pb.request_words(frame, expect)
    assert len(words) <= 8
    await spi.write(sim.core_reg(0, sim.C_FIFO), words, fixed=True)
    got = []
    for _ in range(4000):
        got += await drain(spi)
        if (await spi.read(sim.A_FSET))[0] & 1:
            got += await drain(spi)
            await spi.write(sim.A_FCLR, [1])
            return pb.response(got)
        await ClockCycles(dut.clk, 60)
    raise AssertionError("the message cycle did not end")


async def drain(spi, core=0):
    st = (await spi.read(sim.core_reg(core, sim.C_STATUS)))[0]
    n = (st >> 4) & 15
    return await spi.read(sim.core_reg(core, sim.C_FIFO), n, fixed=True) if n else []


@cocotb.test()
async def pb_cycles_and_timing_1m5(dut):
    """1.5 Mbit/s (CLKDIV 1, 32 clocks per bit): SD1, SD2 and SD3 message
    cycles. The station decodes the requests by its own bit clock and measures
    the idle before each, the spacing of the characters, the edges against its
    bit grid and the driver enable."""
    st = pb.Station(PB_ADDR, pb_echo)
    spi, fe = await pb_start(dut, st)
    assert await pb_cycle(dut, spi, pb.sd1(PB_ADDR, PB_MASTER, 0x49)) == (6, pb.sd1(PB_MASTER, PB_ADDR, 0x00))
    du = bytes([0x00, 0xFF, 0x5A, 0xA5, 0x81])
    want = pb.sd2(PB_MASTER, PB_ADDR, 0x08, du[::-1])
    assert await pb_cycle(dut, spi, pb.sd2(PB_ADDR, PB_MASTER, 0x5D, du)) == (len(want), want)
    want = pb.sd3(PB_MASTER, PB_ADDR, 0x08, bytes(range(1, 9)))
    assert await pb_cycle(dut, spi, pb.sd3(PB_ADDR, PB_MASTER, 0x5D, bytes(range(8)))) == (14, want)
    fe.stop()
    assert [q[1] for q in st.requests] == [pb.sd1(PB_ADDR, PB_MASTER, 0x49), pb.sd2(PB_ADDR, PB_MASTER, 0x5D, du),
                                           pb.sd3(PB_ADDR, PB_MASTER, 0x5D, bytes(range(8)))]
    assert not st.errors, st.errors
    dut._log.info(f"PROFIBUS 1.5 Mbit/s: idle before a request {min(st.tsyn):.2f} bits (>= 33); start-to-start less "
                  f"11 bits at most {max(map(abs, st.gaps)):.3f} ns; edges off the bit grid at most {st.skew:.3f} ns; "
                  f"DE on {st.de_lead[0]:.0f} ns before the start bit, off {max(map(abs, st.de_lag)):.3f} ns after "
                  f"the last stop bit")
    # the chip's bit is 32 clocks of 20.834 ns, the station's 666.667 ns: 0.02 ns per bit apart
    assert min(st.tsyn) >= pb.TSYN and max(map(abs, st.gaps)) < 1.0 and st.skew < 1.0
    assert max(map(abs, st.de_lag)) < 1.0 and st.contention == 0


@cocotb.test()
async def pb_faults_reported(dut):
    """A wrong FCS, a parity error, an idle of two bits inside the answer and
    no answer at all (slot time 300 bits): each sets its own status bit, and
    the cycle after is clean."""
    st = pb.Station(PB_ADDR, pb_echo)
    spi, fe = await pb_start(dut, st)
    du = b"\x11\x22\x33"
    req, want = pb.sd2(PB_ADDR, PB_MASTER, 0x5D, du), pb.sd2(PB_MASTER, PB_ADDR, 0x08, du[::-1])
    for fault, flag, n in (("fcs", pb.ST_FCS, 12), (("parity", 5), pb.ST_PARITY, 12),
                           (("gap", 7, 2.0), pb.ST_SHORT, 7), ("silent", pb.ST_NO_RESPONSE, 0)):
        st.fault = fault
        status, _ = await pb_cycle(dut, spi, req)
        assert status == flag | n, (fault, hex(status))
        assert await pb_cycle(dut, spi, req) == (12, want)
    fe.stop()
    assert not st.errors, st.errors


@cocotb.test()
async def pb_500k(dut):
    """The same program at 500 kbit/s: CLKDIV 3."""
    st = pb.Station(PB_ADDR, pb_echo, bit_rate=500_000)
    spi, fe = await pb_start(dut, st, clkdiv=3 << 8, tsl_bits=pb.TSL[500_000])
    du = b"\xc3\x3c"
    want = pb.sd2(PB_MASTER, PB_ADDR, 0x08, du[::-1])
    assert await pb_cycle(dut, spi, pb.sd2(PB_ADDR, PB_MASTER, 0x5D, du)) == (len(want), want)
    fe.stop()
    assert not st.errors and st.contention == 0 and min(st.tsyn) >= pb.TSYN
    assert max(map(abs, st.gaps)) < 2.0 and st.skew < 2.0


# ------------------------------------------------------------------ HART

def hd_div(clkdiv, k):
    v = clkdiv / k
    assert v >= 1 and v * 256 == int(v * 256), v
    return int(v * 256)


def hd_echo(p):
    return bytes([0x00, 0x40]) + p["data"][::-1]


def hd_answer(req, data):
    p = hd.parse(req)
    return hd.frame((p["delim"] & 0x80) | hd.ACK, p["addr"], p["cmd"], data)


async def hd_cycle(dut, spi, frame, expect=True):
    """One transaction over SPI: the request in one burst, wait for the DONE
    flag, read the RX FIFO to its end. (status word, the answer from its delimiter on)."""
    await spi.write(sim.core_reg(0, sim.C_FIFO), hd.request_words(frame, 5, expect), fixed=True)
    got = []
    for _ in range(6000):
        got += await drain(spi)
        if (await spi.read(sim.A_FSET))[0] & 1:
            got += await drain(spi)
            await spi.write(sim.A_FCLR, [1])
            return hd.response(got)
        await ClockCycles(dut.clk, 100)
    raise AssertionError("the transaction did not end")


@cocotb.test()
async def hart_frames_behind_a_modem(dut):
    """hart_master alone, the device behind the digital side of a modem IC
    (TXD uo0, RTS uo1, RXD ui0, CD ui1). Time is scaled by 625: CLKDIV 1
    instead of 625, 64 clocks per bit, and the device 625 times faster than
    HART; the program's waveform in ticks is the same. A command 0, a wrong
    check byte in the answer, and no answer (the slave time-out, 28 character
    times)."""
    k = 625.0
    dev = hd.HartDevice(respond=hd_echo, mode="modem", speed=k)
    spi = await T.setup(dut, clock_ns=CLK)
    ins = Inputs(spi, 1)
    await spi.write(sim.A_POUT, [1 << 8])
    await spi.write(sim.core_reg(0, sim.C_CRCCTRL), [hd.CRCCTRL])

    def look(t, uo, uio_out, uio_oe):
        dev.feed(t, uo & 1, (uo >> 1) & 1)

    def act(t):
        ins.set(0, dev.rxd(t))
        ins.set(1, dev.cd(t))

    fe = FarEnd(dut, look, act, dev.next_change)
    prog = asm.assemble((FW / "hart_master.pasm").read_text(), hd.defines(8, 9, 16, 17))
    await T.run_program(spi, 0, prog, clkdiv=hd_div(hd.CLKDIV_UART, k))
    req = hd.request(0, 0, b"\x01\x02\x03")
    want = hd_answer(req, bytes([0, 0x40, 3, 2, 1]))
    assert await hd_cycle(dut, spi, req) == (len(want), want)
    assert [(q[1], q[3]) for q in dev.requests] == [(req, 5)] and not dev.errors, dev.errors
    dut._log.info(f"HART (scaled by 625): carrier on {dev.lead[0]:.2f} bits before the first start bit, off "
                  f"{dev.tail[0]:+.3f} bits after the last stop bit; largest idle between characters "
                  f"{dev.max_gap:.3f} bits; edges off the bit grid {dev.skew * k / 1e3:.2f} us of real time")
    assert 1.0 <= dev.lead[0] < 1.2 and abs(dev.tail[0]) < 0.01 and dev.max_gap < 0.12 and dev.skew * k / 1e3 < 2.0
    dev.fault = "check"
    status, _ = await hd_cycle(dut, spi, req)
    assert status == hd.ST_CHECK | len(want), hex(status)
    dev.fault = "silent"
    t0 = now()
    status, _ = await hd_cycle(dut, spi, req)
    assert status == hd.ST_NO_CARRIER and now() - t0 > 28 * dev.tchar
    assert await hd_cycle(dut, spi, req) == (len(want), want)
    fe.stop()
    assert not dev.errors, dev.errors


@cocotb.test()
async def hart_tones_true_speed(dut):
    """hart_fsk_tx alone at its real divider (CLKDIV 39 + 16/256): 2.2 ms of
    1200 Hz and 2.2 ms of 2200 Hz with TXD and RTS driven from pads. Every
    half cycle is within one modulator step (4.88 us) of 416.67 or 227.27 us,
    and the change of tone makes no half cycle outside those two."""
    spi = await T.setup(dut, clock_ns=CLK)
    ins = Inputs(spi, 0b110)                                # TXD ui1 = 1, RTS ui2 = 1
    prog = asm.assemble((FW / "hart_fsk_tx.pasm").read_text(), {"TXD": 17, "RTS": 18, "FSK": 8})
    edges = []

    async def watch():
        while True:
            await ValueChange(dut.uo_out)
            t = now()
            if not edges or bits(dut.uo_out.value) & 1 != edges[-1][1]:
                edges.append((t, bits(dut.uo_out.value) & 1))

    task = cocotb.start_soon(watch())
    await T.run_program(spi, 0, prog, clkdiv=hd_div(hd.CLKDIV_FSK, 1))
    t0 = now()
    await Timer(2200, unit="us")
    ins.set(1, 0)
    t1 = now()
    await Timer(2200, unit="us")
    task.cancel()
    halves = [(a[0], b[0] - a[0]) for a, b in zip(edges, edges[1:])]
    step = 6 * 39.0625 * CLK
    mark = [l for a, l in halves if a + l < t1]
    space = [l for a, l in halves if a > t1 + 500e3]
    dut._log.info(f"HART tones at true speed: 1200 Hz half cycles {[round(x / 1e3, 2) for x in mark]} us, "
                  f"2200 Hz {[round(x / 1e3, 2) for x in space]} us, across the change "
                  f"{[round(l / 1e3, 2) for a, l in halves if a <= t1 < a + l]} us")
    assert len(mark) >= 4 and len(space) >= 6
    assert all(abs(l - 1e9 / 2400) < 1.02 * step for l in mark), mark
    assert all(abs(l - 1e9 / 4400) < 1.02 * step for l in space), space
    assert all(1e9 / 4400 - 1.02 * step < l < 1e9 / 2400 + 1.02 * step for _, l in halves)


@cocotb.test()
async def hart_fsk_three_cores(dut):
    """All three cores: hart_master, the modulator (FSK on uo0) and the
    demodulator (comparator on ui0), the four modem signals on virtual pins.
    Time is scaled by 39.0625 (the FSK cores at CLKDIV 1, the UART at 16; 1024
    clocks per bit; the device's tones at 46.9 and 85.9 kHz): one transaction
    is 5.5 ms of simulated time. The device reads the chip's square wave by
    half-cycle lengths and answers through the chip's demodulator."""
    k = 39.0625
    dev = hd.HartDevice(respond=hd_echo, mode="fsk", speed=k, phase=0.3, delay_chars=1.0)
    spi = await T.setup(dut, clock_ns=CLK)
    ins = Inputs(spi, 0)
    await spi.write(sim.core_reg(0, sim.C_CRCCTRL), [hd.CRCCTRL])
    await spi.apply(host.pin_owner_writes({8: 1, 24: 2, 25: 2}, profile=T.PROFILE))
    await spi.write(sim.A_POUT, [(1 << 26) | (1 << 24)])    # TXD and RXD idle high

    def look(t, uo, uio_out, uio_oe):
        dev.feed(t, uo & 1)

    def act(t):
        ins.set(0, dev.fsk(t))

    fe = FarEnd(dut, look, act, dev.next_change)
    src = lambda n: (FW / f"{n}.pasm").read_text()
    await T.run_program(spi, 2, asm.assemble(src("hart_fsk_rx"), {"FSKIN": 16, "RXDO": 24, "CDO": 25}),
                        clkdiv=hd_div(hd.CLKDIV_FSK, k))
    await T.run_program(spi, 1, asm.assemble(src("hart_fsk_tx"), {"TXD": 26, "RTS": 27, "FSK": 8}),
                        clkdiv=hd_div(hd.CLKDIV_FSK, k))
    await T.run_program(spi, 0, asm.assemble(src("hart_master"), hd.defines(26, 27, 24, 25)),
                        clkdiv=hd_div(hd.CLKDIV_UART, k))
    req = hd.request(0, 3, b"\x5a")
    want = hd_answer(req, bytes([0, 0x40, 0x5A]))
    status, got = await hd_cycle(dut, spi, req)
    fe.stop()
    assert (status, got) == (len(want), want), (hex(status), got.hex())
    tr = dev.tones
    assert [(q[1], q[3]) for q in dev.requests] == [(req, 5)] and not dev.errors, dev.errors
    fm, fs = tr.freq(1) / k, tr.freq(0) / k
    lo, hi = min(h[1] for h in tr.halves), max(h[1] for h in tr.halves)
    step = 6 * CLK
    dut._log.info(f"HART FSK (scaled by 39.0625, in real time): mark {fm:.1f} Hz, space {fs:.1f} Hz; half cycles "
                  f"{lo * k / 1e3:.1f} to {hi * k / 1e3:.1f} us; bit edges off the device's grid by at most "
                  f"{dev.skew * k / 1e3:.1f} us")
    assert abs(fm - 1200) < 12 and abs(fs - 2200) < 22
    assert lo > dev.hs - 1.02 * step and hi < dev.hm + 1.02 * step
    assert dev.skew * k / 1e3 < 40
