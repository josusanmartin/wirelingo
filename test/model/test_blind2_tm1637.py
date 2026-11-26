"""tm1637 firmware on the cycle model (the release chip: 3 cores, 48 MHz)
against the datasheet far end tm1637_device.py, which sees only the two pins.
docs/blind2/tm1637.md."""
import pathlib
import random
import sys

from pe import asm, host, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import tm1637_device as tm

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
NS = 1e9 / 48e6                     # one clock of the 48 MHz chip
DIO, CLK = 0, 1                     # uio0, uio1
NACK, KEY_NACK, STUCK = 0x100, 0x200, 0x400


def header(n, read=False):
    return n | (read << 8)


def words(bs, read=False):
    """The TX FIFO words of one transaction."""
    bs = bytes(bs)
    return [header(len(bs), read)] + [int.from_bytes(bs[i:i + 4], "little") for i in range(0, len(bs), 4)]


class Rig:
    def __init__(self, dev=None, clkdiv=None, hold_clk_low=False):
        self.mh = ModelHost(ncores=3, nbanks=3)
        self.dev = dev or tm.Tm1637()
        self.prog = asm.assemble((FW / "tm1637.pasm").read_text(), {"CLK": CLK, "DIO": DIO})
        self.hold_clk_low = hold_clk_low
        mh = self.mh
        mh.pull_up = 3
        mh.write(sim.A_POUT, 3)             # released, before open drain is switched on
        mh.write(sim.A_OD, 3)
        kw = {} if clkdiv is None else {"clkdiv": clkdiv}
        mh.apply(host.load_program(0, self.prog, **kw))
        mh.start(1)

    def step(self):
        mh = self.mh
        t = mh.chip.cycle * NS
        _, out, oe = mh.chip.outputs()
        low = oe & ~out
        self.dev.feed(t, (low >> CLK) & 1, (low >> DIO) & 1)
        c, d = self.dev.drive(t + NS - 0.001)      # the bus as the next clock edge samples it
        mh.ext_oe = ((c or self.hold_clk_low) << CLK) | (d << DIO)
        mh.uio = 0
        mh.step()

    def txn(self, bs, read=False, gap=0, limit=400_000):
        """One transaction; `gap` clocks between the FIFO words (a slow host)."""
        ws = words(bs, read)
        for _ in range(limit):
            if ws and self.mh.tx_level(0) < 8:
                self.mh.push(0, ws.pop(0))
                for _ in range(gap):
                    self.step()
            self.step()
            if self.mh.chip.cores[0].rxf:
                r = self.mh.pop_all(0)
                assert len(r) == 1 and not ws, (r, ws)
                return r[0]
        raise AssertionError("no reply")

    def idle(self, n=2000):
        for _ in range(n):
            self.step()


def test_words():
    r = Rig()
    assert len(r.prog.words) == 51


def test_datasheet_flow_auto_increment():
    """The datasheet's flow chart: data command, address + 6 bytes, display
    control. Every figure the far end measured, exactly (pull-up rise 1.2 us)."""
    r = Rig()
    segs = [0x3F, 0x06, 0x5B, 0x4F, 0x66, 0x6D]
    assert r.txn([0x40]) == 1 << 12
    assert r.txn([0xC0] + segs) == 7 << 12
    assert r.txn([0x8F]) == 1 << 12
    r.idle()
    d = r.dev
    assert d.transactions() == [[0x40], [0xC0] + segs, [0x8F]]
    assert d.ram == segs and d.on and d.brightness == 7 and not d.fixed
    assert not d.errors, d.errors
    seen = {k: v for k, v in d.seen.items() if k != "bus_free"}
    assert seen == {"start_hold": 5000.0, "clk_low": 7200.0, "clk_high": 3800.0, "period": 11000.0,
                    "setup": 3000.0, "hold": 6800.0, "stop_setup": 5000.0}, seen
    assert d.seen["bus_free"] >= 5000


def test_figures_at_the_pads():
    """With an ideal pull-up (no rise time) the far end sees the pads' own
    timing: the numbers in the firmware header."""
    r = Rig(tm.Tm1637(rise_ns=0.0, key=tm.key_code(1, 1)))
    assert r.txn([0xC0, 0xAA, 0x55]) == 3 << 12
    assert r.txn([0x42], read=True) == (1 << 12) | 0xF7
    r.idle()
    seen = {k: v for k, v in r.dev.seen.items() if k != "bus_free"}
    assert not r.dev.errors, r.dev.errors
    assert seen == {"start_hold": 5000.0, "clk_low": 5000.0, "clk_high": 5000.0, "period": 11000.0,
                    "period_key": 10000.0, "setup": 3000.0, "hold": 8000.0, "stop_setup": 5000.0}, seen
    # limits: period >= 2000 (>= 4000 reading keys), low >= 400, high >= 1000, setup and hold >= 100


def test_fixed_address():
    r = Rig()
    assert r.txn([0x44]) == 1 << 12
    assert r.txn([0xC3, 0x7F]) == 2 << 12
    assert r.txn([0xC5, 0x01]) == 2 << 12
    assert r.txn([0xC7, 0xEE]) == 2 << 12     # C6H or higher: acknowledged, ignored
    assert r.dev.ram == [0, 0, 0, 0x7F, 0, 0x01] and r.dev.fixed
    r.idle()
    assert not r.dev.errors, r.dev.errors


def test_every_byte_value_lsb_first():
    """All 256 values, six per transaction: the bit order."""
    r = Rig()
    r.txn([0x40])
    for base in range(0, 256, 6):
        vals = [(base + i) & 255 for i in range(6)]
        assert r.txn([0xC0] + vals) == 7 << 12
        assert r.dev.ram == vals
    r.idle()
    assert not r.dev.errors, r.dev.errors


def test_every_key_code():
    """The 16 codes of the datasheet's table and 'no key', read after 0x42."""
    r = Rig()
    codes = [tm.key_code(k, sg) for k in (1, 2) for sg in range(1, 9)] + [tm.KEY_NONE]
    assert codes[0] == 0xF7 and codes[8] == 0xEF and len(set(codes)) == 17
    for c in codes:
        r.dev.key = c
        assert r.txn([0x42], read=True) == (1 << 12) | c
    r.idle()
    assert r.dev.transactions()[-1] == [0x42, ("key", 0xFF)]
    assert not r.dev.errors, r.dev.errors
    assert r.dev.seen["period_key"] == 10000.0        # 100 kHz, "less than 250K"


def test_random_keys_and_writes():
    rng = random.Random(1637)
    r = Rig()
    r.txn([0x40])
    for _ in range(40):
        if rng.random() < 0.5:
            r.dev.key = rng.randrange(256)
            assert r.txn([0x42], read=True) == (1 << 12) | r.dev.key
        else:
            a = rng.randrange(6)
            bs = [rng.randrange(256) for _ in range(rng.randrange(1, 7 - a))]
            assert r.txn([0xC0 | a] + bs) == (len(bs) + 1) << 12
            assert r.dev.ram[a:a + len(bs)] == bs
    r.idle()
    assert not r.dev.errors, r.dev.errors


def test_absent_device_is_reported():
    """Nothing on the bus: the first byte is not acknowledged, the other six
    are not clocked out, a STOP follows, and the FIFO is back in step."""
    r = Rig(tm.Tm1637(present=False))
    assert r.txn([0xC0, 1, 2, 3, 4, 5, 6]) == NACK
    assert r.txn([0x42], read=True) == NACK           # and no key byte is read
    assert r.txn([0x88]) == NACK
    r.idle()
    kinds = [k for _, k, _ in r.dev.log]
    assert kinds == ["start", "stop"] * 3
    assert not r.dev.errors, r.dev.errors
    assert r.mh.tx_level(0) == 0 and r.mh.chip.cores[0].pc == 0


def test_nack_in_the_middle_is_reported():
    for k in range(7):
        r = Rig(tm.Tm1637(nack_at=k))
        assert r.txn([0xC0, 1, 2, 3, 4, 5, 6]) == NACK | (k << 12)
        assert r.dev.bytes_seen() == [0xC0, 1, 2, 3, 4, 5, 6][:k]
        r.dev.nack_at = None
        assert r.txn([0xC0, 9, 8, 7, 6, 5, 4]) == 7 << 12      # the next header is read as a header
        assert r.dev.ram == [9, 8, 7, 6, 5, 4]
        r.idle()
        assert not r.dev.errors, r.dev.errors


def test_missing_ack_after_the_key_byte_is_reported():
    r = Rig(tm.Tm1637(key=0xF4, key_ack=False))
    assert r.txn([0x42], read=True) == KEY_NACK | (1 << 12) | 0xF4


def test_stuck_bus_is_reported():
    """DIO held low by the far end, then CLK held low by something else:
    nothing is clocked, the reply says so, the FIFO stays in step."""
    r = Rig(tm.Tm1637(dio_stuck=True))
    assert r.txn([0xC0, 1, 2, 3, 4, 5]) == STUCK
    assert r.txn([0x8F]) == STUCK
    r = Rig(hold_clk_low=True)
    assert r.txn([0x40]) == STUCK
    assert r.txn([0xC0, 1, 2, 3, 4, 5]) == STUCK
    assert r.dev.bytes_seen() == []
    r.hold_clk_low = False
    r.idle(200)
    assert r.txn([0xC0, 1, 2]) == 3 << 12


def test_slow_host_stretches_clk_low():
    """Data words pushed 300 us apart: CLK waits low between bytes."""
    r = Rig()
    assert r.txn([0xC0, 1, 2, 3, 4, 5, 6], gap=14400) == 7 << 12
    r.idle()
    assert r.dev.ram == [1, 2, 3, 4, 5, 6]
    assert not r.dev.errors, r.dev.errors
    assert r.dev.seen["clk_high"] == 3800.0


def test_pull_up_limit():
    """The slowest pull-up the timing carries: with a 3.9 us rise everything
    still meets the datasheet; at 4.1 us the far end sees CLK high for less
    than tWAIT and says so (the firmware does not watch CLK rise)."""
    r = Rig(tm.Tm1637(rise_ns=3900.0, key=0xE8))
    assert r.txn([0xC0, 0x12]) == 2 << 12
    assert r.txn([0x42], read=True) == (1 << 12) | 0xE8
    r.idle()
    assert not r.dev.errors, r.dev.errors
    r = Rig(tm.Tm1637(rise_ns=4100.0))
    r.txn([0xC0, 0x12])
    assert any(e.startswith("clk_high") for e in r.dev.errors), r.dev.errors


def test_far_end_rejects_a_fast_host():
    """The far end has teeth: the same firmware with a 12 times faster tick
    (CLKDIV 4: a 917 ns clock period) breaks Fmax and tWAIT, and it says so."""
    r = Rig(tm.Tm1637(rise_ns=0.0), clkdiv=4 << 8)
    r.txn([0xC0, 0x12])
    assert any(e.startswith("period") for e in r.dev.errors), r.dev.errors
    assert any(e.startswith("clk_high") for e in r.dev.errors), r.dev.errors
