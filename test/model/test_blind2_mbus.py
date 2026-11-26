"""mbus_master firmware on the cycle model (the release chip, 48 MHz) against
the slave model mbus_device.py, which sees only the level converter's two
logic pins. docs/blind2/mbus.md.

Most tests run at 38400 baud to keep the simulated time short (one bit is
1250 clocks there, 20000 at 2400 baud); one exchange runs at 2400 and one at
9600. The firmware counts ticks of its divider, 16 per bit at every rate."""
import pathlib
import sys

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import mbus_device as mb

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
F_CLK = 48e6
NS = 1e9 / F_CLK
TX, RX = 8, 16                      # uo0, ui0


class Rig:
    def __init__(self, dev, crcctrl=mb.CRCCTRL, clkdiv=None, stuck=None):
        self.baud, self.dev, self.stuck = dev.baud, dev, stuck
        baud = dev.baud
        self.mh = mh = ModelHost(ncores=3, nbanks=3)
        self.prog = asm.assemble((FW / "mbus_master.pasm").read_text(), mb.defines(baud, TX, RX))
        mh.ui = 1
        mh.write(sim.A_POUT, 1 << TX)               # mark before the core starts
        mh.write(sim.core_reg(0, sim.C_CRCCTRL), crcctrl)
        mh.apply(host.load_program(0, self.prog, clkdiv=clkdiv or mb.clkdiv(baud, F_CLK)[0]))
        mh.start(1)
        self.tx_falls = 0
        self.last_tx = 1

    def now(self):
        return self.mh.chip.cycle * NS

    def step(self):
        mh = self.mh
        t = mh.chip.cycle * NS
        tx = (mh.chip.outputs()[0] >> (TX - 8)) & 1
        self.tx_falls += self.last_tx and not tx
        self.last_tx = tx
        self.dev.feed(t, tx)
        v = self.dev.drive(t + NS - 0.001)          # RX as the next clock edge samples it
        mh.ui = v if self.stuck is None else self.stuck
        mh.step()

    def xfer(self, body, expect=True, gap=0, limit=8_000_000):
        """One request and what came back: (bytes, end-word fields, raw words)."""
        ws = mb.request_words(body, expect)
        got = []
        for _ in range(limit):
            if ws and self.mh.tx_level(0) < 8:
                self.mh.push(0, ws.pop(0))
                for _ in range(gap):
                    self.step()
            self.step()
            if self.mh.chip.cores[0].rxf:
                got += self.mh.pop_all(0)
                if got[-1] >> 31:
                    return mb.parse(got, self.baud) + (got,)
        raise AssertionError(f"no end word: {[hex(w) for w in got]}")


def slave(**kw):
    return mb.MbusSlave(baud=38400, **kw)


def test_words_and_dividers():
    """142 words; the 16.8 divider gives every usual M-Bus rate exactly at 48 MHz."""
    prog = asm.assemble((FW / "mbus_master.pasm").read_text(), mb.defines(2400, TX, RX))
    assert len(prog.words) == 142
    for baud, div in ((300, 10000.0), (2400, 1250.0), (9600, 312.5), (38400, 78.125)):
        d, real = mb.clkdiv(baud, F_CLK)
        assert d / 256 == div and real == baud
        assert 0 < mb.rto(baud) < 65536
    assert mb.rto(2400) == 330 * 16 + 1920 - 32


def test_snd_nke_at_2400_baud():
    """The mandatory exchange at the usual rate: SND_NKE, answered with E5
    after 11 bit times. Bit edges on the 416.67 us grid to the clock."""
    dev = mb.MbusSlave(addr=1, baud=2400)
    r = Rig(dev)
    data, end, _ = r.xfer([0x40, 1])
    assert data == b"\xE5" and end["type"] == mb.T_SINGLE and end["flags"] == 0
    assert dev.requests[0][1] == bytes.fromhex("1040014116")
    assert not dev.errors and dev.seen == {"grid_ns": 0.0, "pause_ns": 0.0}, (dev.errors, dev.seen)
    assert 11.0 <= end["turnaround_bits"] <= 11.13, end
    # 33 bit times of mark before the request (and about one more of start-up), then 5 characters
    assert 0 < dev.requests[0][0] - (33 + 55) * 1e9 / 2400 < 1.5 * 1e9 / 2400


def test_req_ud2_at_9600_baud():
    dev = mb.MbusSlave(addr=0x21, baud=9600, data=b"\x01\x02")
    r = Rig(dev)
    data, end, _ = r.xfer([0x5B, 0x21])
    assert data == mb.long_frame(0x08, 0x21, 0x72, b"\x01\x01\x02")
    assert end["type"] == mb.T_LONG and end["flags"] == 0
    assert not dev.errors and dev.seen == {"grid_ns": 0.0, "pause_ns": 0.0}


def test_req_ud2_fcb_and_snd_ud():
    """REQ_UD2 with the FCB toggling (new data) and repeated (the same
    telegram again), a SND_UD long frame with 21 bytes, a broadcast."""
    dev = slave(addr=5, data=b"\x78\x56\x34\x12")
    r = Rig(dev)
    assert r.xfer([0x40, 5])[0] == b"\xE5"
    first, end, _ = r.xfer([0x7B, 5])
    assert first == mb.long_frame(0x08, 5, 0x72, b"\x01\x78\x56\x34\x12") and end["type"] == mb.T_LONG
    assert end["flags"] == 0 and 11.0 <= end["turnaround_bits"] <= 11.13
    assert r.xfer([0x7B, 5])[0] == first                       # same FCB: repeated
    assert r.xfer([0x5B, 5])[0] == mb.long_frame(0x08, 5, 0x72, b"\x02\x78\x56\x34\x12")
    payload = bytes(range(0x30, 0x30 + 18))
    data, end, _ = r.xfer([0x53, 5, 0x51] + list(payload))
    assert data == b"\xE5" and end["flags"] == 0 and dev.user_data == bytes([0x51]) + payload
    data, end, raw = r.xfer([0x40, 255], expect=False)
    assert raw == [0x80000000]
    for _ in range(40000):
        r.step()
    assert [f for _, f in dev.requests] == [
        mb.short_frame(0x40, 5), mb.short_frame(0x7B, 5), mb.short_frame(0x7B, 5), mb.short_frame(0x5B, 5),
        mb.long_frame(0x53, 5, 0x51, payload), mb.short_frame(0x40, 255)]
    assert len(dev.replies) == 5                               # none to the broadcast
    assert not dev.errors and dev.seen == {"grid_ns": 0.0, "pause_ns": 0.0}, (dev.errors, dev.seen)


@pytest.mark.parametrize("fault,at,flag", [
    ("cs", 0, mb.F_CS), ("parity", 6, mb.F_PAR), ("stop", 5, mb.F_FRAME), ("end", 0, mb.F_FMT),
    ("l", 0, mb.F_FMT | mb.F_SHORT), ("cut", 7, mb.F_SHORT)])
def test_faulty_reply_is_reported(fault, at, flag):
    """Each fault the document lists for a reply is reported in the end word,
    and the next exchange works."""
    dev = slave(addr=5, fault=fault, fault_at=at)
    r = Rig(dev)
    data, end, _ = r.xfer([0x5B, 5])
    if fault == "stop":                                        # what follows a broken character may be misread too
        assert end["flags"] & flag
    else:
        assert end["flags"] == flag, (fault, hex(end["flags"]))
        assert data == dev.replies[0][1]                       # the characters as they came
    dev.fault = None
    data, end, _ = r.xfer([0x5B, 5])
    assert end["flags"] == 0 and end["type"] == mb.T_LONG and data == dev.replies[1][1]


def test_parity_fault_in_a_single_character():
    dev = slave(addr=5, fault="parity", fault_at=0)
    r = Rig(dev)
    data, end, _ = r.xfer([0x40, 5])
    assert data == b"\xE5" and end["flags"] == mb.F_PAR


def test_no_reply_times_out_after_330_bits_and_50_ms():
    """A silent slave: the end word says so, 330 bit times + 50 ms after the
    request's last stop bit (58.59 ms at 38400 baud), not before, and less
    than one bit time after (the program gives up on that tick; the word is
    in the FIFO 11 ticks later)."""
    dev = slave(addr=5, fault="none")
    r = Rig(dev)
    data, end, raw = r.xfer([0x5B, 5])
    assert data == b"" and end["flags"] == mb.F_NOREPLY and end["type"] == 0 and end["left"] == 0
    waited = r.now() - dev.requests[0][0]
    want = 330 * 1e9 / 38400 + 50e6
    assert 0 <= waited - want < 1e9 / 38400, (waited, want)


def test_early_and_late_replies_are_measured():
    """The end word carries when the reply started: a slave answering after 5
    bit times (too early: the document says at least 11) is visible to the host."""
    for bits in (5.0, 11.0, 40.0):
        dev = slave(addr=5, reply_bits=bits)
        r = Rig(dev)
        data, end, _ = r.xfer([0x40, 5])
        assert data == b"\xE5" and end["flags"] == 0
        assert bits <= end["turnaround_bits"] <= bits + 0.13, (bits, end)


@pytest.mark.parametrize("err", [-0.02, 0.02])
def test_slave_baud_rate_tolerance(err):
    """A slave 2 % fast or slow is still read (11-bit characters,
    re-synchronised on every start bit)."""
    dev = slave(addr=5, baud_err=err, data=bytes(range(16)))
    r = Rig(dev)
    data, end, _ = r.xfer([0x5B, 5])
    assert end["flags"] == 0 and data == dev.replies[0][1]


def test_slave_far_off_rate_is_not_accepted_silently():
    dev = slave(addr=5, baud_err=0.08, data=bytes(range(16)))
    r = Rig(dev)
    data, end, _ = r.xfer([0x5B, 5])
    assert end["flags"] != 0


def test_converter_echo_and_slave_pauses():
    """A level converter that echoes our characters on RX, and a slave that
    leaves one bit time of mark between its characters."""
    dev = slave(addr=5, echo=True, echo_ns=8000.0, pause_bits=1.0)
    r = Rig(dev)
    assert r.xfer([0x40, 5])[0] == b"\xE5"
    data, end, _ = r.xfer([0x5B, 5])
    assert end["flags"] == 0 and data == dev.replies[1][1]


def test_line_stuck_at_space_is_reported():
    """RX held at space (a shorted bus): nothing is sent, the end word says
    so, and the FIFO stays in step."""
    dev = slave(addr=5)
    r = Rig(dev, stuck=0)
    data, end, raw = r.xfer([0x53, 5, 0x51, 1, 2, 3, 4, 5])
    assert raw == [0x80000000 | mb.F_BUSY] and r.tx_falls == 0
    r.stuck = None
    assert r.xfer([0x40, 5])[0] == b"\xE5"


def test_late_host_shows_as_a_pause():
    """The second data word pushed 1.7 ms after the one before: the line
    marks for about 7 bit times between two characters. The slave model
    measures the pause and still takes the telegram; it is the host's to avoid."""
    dev = slave(addr=5)
    r = Rig(dev)
    data, end, _ = r.xfer([0x53, 5, 0x51, 1, 2, 3, 4], gap=80000)
    assert data == b"\xE5" and not dev.errors, dev.errors
    assert 1e9 / 38400 < dev.seen["pause_ns"] < 22e9 / 38400


def test_far_end_rejects_a_master_without_parity():
    """The far end has teeth: with the CRC tap left unconfigured the parity
    bit is wrong, and the slave neither accepts nor answers."""
    dev = slave(addr=5)
    r = Rig(dev, crcctrl=0)
    data, end, _ = r.xfer([0x5B, 5])
    assert dev.errors and not dev.requests and end["flags"] == mb.F_NOREPLY


def test_far_end_sees_a_wrong_divider():
    """... and a master 1.6 % off the rate shows on the bit grid."""
    dev = slave(addr=5)
    r = Rig(dev, clkdiv=mb.clkdiv(38400 / 1.016, F_CLK)[0])
    r.xfer([0x40, 5])
    assert dev.seen["grid_ns"] > 3000
