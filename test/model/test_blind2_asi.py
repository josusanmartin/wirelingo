"""asi_master firmware on the cycle model of the release chip (3 cores,
48 MHz) against the digital side of an AS-i transceiver with one slave
(asi_device.py), written from the public data sheets. docs/blind2/asi.md."""
import pathlib
import sys

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import asi_device as ad

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
CLK_NS = 1000 / 48
TX, RX = 0, 16                        # uio0 (with a pull-up), ui0
END, START, PARITY, CODE, LENGTH, NORESP = 0x100, 0x200, 0x400, 0x800, 0x1000, 0x2000
SRC = (FW / "asi_master.pasm").read_text()


def load():
    return asm.assemble(SRC, {"TX": TX, "RX": RX})


def req(cb, addr, info):
    """The TX word: CB, A4..A0, I4..I0 from bit 31 down."""
    return (cb << 31) | (addr << 26) | (info << 21)


def wire(cb, addr, info):
    """The 14 bits a request must put on the line."""
    body = [cb] + [(addr >> i) & 1 for i in (4, 3, 2, 1, 0)] + [(info >> i) & 1 for i in (4, 3, 2, 1, 0)]
    return [0] + body + [sum(body) & 1, 1]


class Rig:
    def __init__(self, clkdiv=None, **bus):
        self.mh = ModelHost(ncores=3, nbanks=3)
        self.dev = ad.AsiBus(**bus)
        self.mh.pull_up = 1 << TX
        kw = {} if clkdiv is None else {"clkdiv": clkdiv}
        self.mh.apply(host.load_program(0, load(), out_pins=(TX, 1), in_pins=RX, **kw))
        self.mh.write(sim.core_reg(0, sim.C_CRCCTRL), 0x100001)      # the parity tap
        self.mh.start(1)
        self.rx = []

    def step(self):
        m = self.mh
        t = round(m.chip.cycle * CLK_NS, 4)
        self.dev.feed(t, (m.bus_uio() >> TX) & 1)
        m.ui = self.dev.drive(t + CLK_NS - 0.001)[0]
        m.step()
        if m.chip.cores[0].rxf:
            self.rx += m.pop_all(0)

    def run_us(self, us):
        for _ in range(int(us * 1000 / CLK_NS)):
            self.step()

    def ask(self, *reqs, limit=40_000):
        """Queue the requests together; (data, flags, t) per reply."""
        for r in reqs:
            self.mh.push(0, req(*r))
        for _ in range(limit * len(reqs)):
            self.step()
            if len(self.rx) >= len(reqs):
                out, self.rx = self.rx, []
                return [(w & 15, w & 0x3F00, w >> 16) for w in out]
        raise AssertionError(f"no reply: {self.rx}")


def test_size():
    assert len(load().words) == 68


def test_line_idles_high_before_the_first_request():
    r = Rig()
    r.run_us(50)
    assert not r.dev.edges and (r.mh.bus_uio() >> TX) & 1


def test_calls_of_the_data_sheet_table():
    """Every call of the ASI4U data sheet's Table 3.2 that this slave model
    answers, with the bits checked on the line."""
    r = Rig(address=1, inputs=0x9, io_code=0x7, id_code=0xA, status=0x1)
    assert r.ask((0, 1, 0x06)) == [(0x9, 0, 31)]              # Data_Exchange: outputs 0110, inputs back
    assert r.dev.outputs == 0x6 and r.dev.telegrams[-1] == wire(0, 1, 0x06)
    assert r.ask((0, 1, 0x1C))[0][:2] == (0xC, 0)             # Write_Parameter 1100
    assert r.dev.params == 0xC
    assert r.ask((1, 1, ad.READ_IO))[0][:2] == (0x7, 0)
    assert r.ask((1, 1, ad.READ_ID))[0][:2] == (0xA, 0)
    assert r.ask((1, 1, ad.READ_STATUS))[0][:2] == (0x1, 0)
    assert r.dev.telegrams[-1] == [0, 1, 0, 0, 0, 0, 1, 1, 1, 1, 1, 0, 0, 1]     # Read_Status to address 1
    assert r.ask((1, 1, ad.RESET))[0][:2] == (0x6, 0)
    assert r.dev.telegrams[-1] == [0, 1, 0, 0, 0, 0, 1, 1, 1, 1, 0, 0, 1, 1]     # Reset_Slave to address 1
    assert r.ask((1, 1, ad.DELETE_ADDR))[0][:2] == (0x0, 0)
    assert r.dev.address == 0
    assert r.ask((0, 0, 21))[0][:2] == (0x6, 0)               # Address_Assignment: 0 -> 21
    assert r.dev.address == 21
    assert r.ask((0, 21, 0x0F))[0][:2] == (0x9, 0)
    assert r.ask((1, 31, 0b10101)) == [(0, NORESP, 127)]      # the broadcast reset: nobody answers
    assert r.dev.telegrams[-1] == [0, 1, 1, 1, 1, 1, 1, 1, 0, 1, 0, 1, 1, 1]     # spelled out in the data sheet
    assert not r.dev.errors, r.dev.errors


def test_every_address_and_data_value():
    for addr in (1, 2, 15, 16, 30, 31):
        r = Rig(address=addr)
        for d in range(16):
            r.dev.inputs = d ^ 0x5
            assert r.ask((0, addr, d)) == [(d ^ 0x5, 0, 31)]
            assert r.dev.outputs == d and r.dev.telegrams[-1] == wire(0, addr, d)
        assert not r.dev.errors, r.dev.errors


def test_figures_at_the_pads():
    """Three queued requests: every edge on the 3 us grid, the request 84 us
    long, the response found, and the next request's start bit 3.33 bit times
    after the response ended (the slave pause is 1.5 to 2)."""
    r = Rig()
    assert r.ask((0, 1, 1), (0, 1, 2), (0, 1, 3)) == [(5, 0, 31)] * 3
    assert not r.dev.errors, r.dev.errors
    seen = r.dev.seen
    assert seen["edge_err_ns"] < 0.001
    assert seen["request_ns"] == pytest.approx(84000, abs=0.01)
    assert seen["response_start_ns"] == pytest.approx(18000, abs=0.01)          # the slave's own 3 bit times
    assert seen["pause_after_response_bits"] == pytest.approx(40 / 12, abs=1e-6)  # 20 us
    assert seen["cycle_ns"] == pytest.approx(164000, abs=0.01)                  # 84 + 18 + 42 + 20 us


@pytest.mark.parametrize("pause", [2.0, 2.5, 3.0, 5.0, 8.0, 10.0])
def test_master_pause_window(pause):
    """A slave may begin its start bit 2 to 10 bit times after the request;
    the reply's t gives the pause to within a tick (1/12 bit)."""
    r = Rig(pause_bits=pause)
    (data, flags, t), = r.ask((0, 1, 0))
    assert (data, flags) == (5, 0)
    assert 0 <= (t + 6) / 12 - pause <= 1 / 12 + 0.01
    assert not r.dev.errors, r.dev.errors


def test_no_slave_and_late_slave():
    r = Rig(address=7)
    t0 = r.mh.chip.cycle
    assert r.ask((0, 1, 0)) == [(0, NORESP, 127)]
    gave_up = r.dev.t_req_end + 139 * 500               # 139 ticks after the request ended
    assert 0 < r.mh.chip.cycle * CLK_NS - gave_up < 6000       # 10 ticks to build and push the reply
    assert r.ask((0, 7, 0)) == [(5, 0, 31)]             # the core lives
    assert r.dev.seen["pause_after_silence_bits"] > 10
    assert Rig(pause_bits=12.0).ask((0, 1, 0)) == [(0, NORESP, 127)]
    assert not r.dev.errors, r.dev.errors


@pytest.mark.parametrize("fault,flags", [("parity", PARITY), ("end", END | PARITY), ("long", LENGTH),
                                         ("code", CODE | PARITY), ("none", NORESP)])
def test_faulty_response_is_reported(fault, flags):
    r = Rig(fault=fault)
    (data, got, t), = r.ask((0, 1, 0))
    assert got == flags, hex(got)
    r.dev.fault = None
    r.run_us(100)
    assert r.ask((0, 1, 0)) == [(5, 0, 31)]


@pytest.mark.parametrize("bit_ns", [5820, 5900, 6100, 6180])
def test_slave_bit_time_off_by_3_percent(bit_ns):
    r = Rig(slave_bit_ns=bit_ns, inputs=0xA)
    assert r.ask((0, 1, 0))[0][:2] == (0xA, 0)
    r.dev.inputs = 0x5
    assert r.ask((0, 1, 0))[0][:2] == (0x5, 0)


def test_slave_bit_time_off_by_9_percent_is_flagged():
    for bit_ns in (5460, 6540):
        r = Rig(slave_bit_ns=bit_ns, inputs=0xA)
        assert r.ask((0, 1, 0))[0][1] != 0


@pytest.mark.parametrize("loopback", [0.0, 4900.0, 6500.0])
def test_echo_of_the_request_is_not_taken_for_a_response(loopback):
    """The transceiver's receive output repeats the send signal 4.9 to 6.5 us
    late; with nobody answering, the reply must still be NORESP."""
    r = Rig(address=9, loopback_ns=loopback)
    for info in (0, 0x1F, 0x0A, 0x15):
        assert r.ask((0, 1, info)) == [(0, NORESP, 127)]
    r.dev.address = 1
    assert r.ask((0, 1, 0)) == [(5, 0, 31)]


def test_far_end_rejects_a_wrong_bit_time_and_a_bad_request():
    r = Rig(clkdiv=26 << 8)                 # 6.5 us per bit
    r.ask((0, 1, 0))
    assert any("grid" in e for e in r.dev.errors), r.dev.errors
    bus = ad.AsiBus()
    bits = wire(0, 1, 5)
    bits[12] ^= 1                           # wrong parity, sent by hand
    t = 1000.0
    for b in bits:
        for half in (1 - b, b):
            bus.feed(t, half)
            t += ad.HALF
    bus.feed(t, 1)
    bus.feed(t + 20000, 1)
    assert any("parity" in e for e in bus.errors) and bus.responses == []
