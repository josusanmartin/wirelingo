"""microwire_93c firmware on the cycle model of the release chip (3 cores,
48 MHz) against a data-sheet far end (microwire_device.py) that sees only pad
levels. docs/blind2/microwire.md."""
import pathlib
import random
import sys

import pytest

from pe import asm, host
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import microwire_device as mw

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
CLK_NS = 1000 / 48                    # the release chip's 48 MHz
CS, CLK, DI, DO = 9, 8, 10, 16        # uo1, uo0, uo2, ui0
NODUMMY, TIMEOUT, NOBUSY = 1 << 16, 1 << 17, 1 << 18
OP_READ, OP_WRITE, OP_ERASE, OP_00 = 2, 1, 3, 0


def load(abits=6, dbits=16, pn=2, pt=40000):
    return asm.assemble((FW / "microwire_93c.pasm").read_text(),
                        {"CS": CS, "DO": DO, "ABITS": abits, "DBITS": dbits, "PN": pn, "PT": pt})


def ins(op, addr, data=0, count=1, abits=6, dbits=16):
    """The TX word: start bit, opcode, address, data from bit 31 down; for a
    READ the word count less one in [7:0]."""
    w = (1 << 31) | (op << 29) | (addr << (29 - abits)) | (data << (29 - abits - dbits))
    return w | (count - 1 if op == OP_READ else 0)


def ewen(abits=6):
    return ins(OP_00, 3 << (abits - 2), abits=abits)


def ewds(abits=6):
    return ins(OP_00, 0, abits=abits)


def eral(abits=6):
    return ins(OP_00, 2 << (abits - 2), abits=abits)


def wral(data, abits=6, dbits=16):
    return ins(OP_00, 1 << (abits - 2), data, abits=abits, dbits=dbits)


class Rig:
    """One core, the device on four pads. dev=None: an empty socket (DO's pull-up)."""

    def __init__(self, dev="default", clkdiv=None, drain=True, **fw):
        self.mh = ModelHost(ncores=3, nbanks=3)
        self.dev = mw.Eeprom93(twc=200e3) if dev == "default" else dev
        kw = {} if clkdiv is None else {"clkdiv": clkdiv}
        self.prog = load(**fw)
        self.mh.apply(host.load_program(0, self.prog, out_pins=(DI, 1), in_pins=DO, side_pins=CLK, **kw))
        self.mh.start(1)
        self.rx = []
        self.drain = drain

    def now(self):
        return round(self.mh.chip.cycle * CLK_NS, 4)

    def step(self):
        m, t = self.mh, self.now()
        uo = m.chip.outputs()[0]
        level, oe = 1, 0
        if self.dev:
            self.dev.feed(t, (uo >> (CS - 8)) & 1, (uo >> (CLK - 8)) & 1, (uo >> (DI - 8)) & 1)
            # what the pad shows just before the clock edge that ends this cycle
            level, oe = self.dev.drive(t + CLK_NS - 0.001)
        m.ui = level if oe else 1         # the board's pull-up on DO
        m.step()
        if self.drain and m.chip.cores[0].rxf:
            self.rx += m.pop_all(0)

    def cmd(self, word, n=1, limit=3_000_000):
        self.mh.push(0, word)
        for _ in range(limit):
            self.step()
            if len(self.rx) >= n:
                out, self.rx = self.rx[:n], self.rx[n:]
                return out
        raise AssertionError(f"no reply to {word:#x}")


def test_size():
    assert len(load().words) == 55


def test_write_needs_ewen_then_reads_back():
    r = Rig()
    assert r.cmd(ins(OP_WRITE, 5, 0xA55A)) == [NOBUSY]            # powers up write-disabled
    assert r.dev.mem[5] == 0xFFFF
    assert r.cmd(ewen()) == [0]
    assert r.cmd(ins(OP_WRITE, 5, 0xA55A)) == [0]
    assert r.cmd(ins(OP_WRITE, 6, 0x1234)) == [0]
    assert r.cmd(ins(OP_WRITE, 63, 0x8001)) == [0]
    assert r.dev.mem[5] == 0xA55A and r.dev.mem[6] == 0x1234 and r.dev.mem[63] == 0x8001
    assert r.cmd(ins(OP_READ, 5)) == [0xA55A]
    assert r.cmd(ins(OP_READ, 63)) == [0x8001]
    assert r.cmd(ins(OP_READ, 5, count=3), 3) == [0xA55A, 0x1234, 0xFFFF]     # sequential
    assert r.cmd(ins(OP_ERASE, 5)) == [0]
    assert r.cmd(ins(OP_READ, 5)) == [0xFFFF]
    assert r.cmd(ewds()) == [0]
    assert r.cmd(ins(OP_WRITE, 6, 0)) == [NOBUSY]
    assert r.cmd(ins(OP_ERASE, 6)) == [NOBUSY]
    assert r.dev.mem[6] == 0x1234
    assert not r.dev.errors, r.dev.errors
    assert r.dev.extra_clocks == 0
    kinds = [k for _, k, _, _ in r.dev.log if not k.startswith("READ")]
    assert kinds == ["WRITE ignored (write-disabled)", "EWEN", "WRITE", "WRITE", "WRITE", "ERASE", "EWDS",
                     "WRITE ignored (write-disabled)", "ERASE ignored (write-disabled)"]


def test_eral_wral():
    """Functional only: the data sheet specifies both for VCC >= 4.5 V."""
    r = Rig()
    r.cmd(ewen())
    assert r.cmd(wral(0x0F0F)) == [0]
    assert r.dev.mem == [0x0F0F] * 64
    assert r.cmd(eral()) == [0]
    assert r.dev.mem == [0xFFFF] * 64
    assert not r.dev.errors, r.dev.errors


def test_eight_bit_organisation():
    """93x46A: 7 address bits, 8 data bits (Table 1-4)."""
    r = Rig(mw.Eeprom93(abits=7, dbits=8, twc=100e3), abits=7, dbits=8)
    k = dict(abits=7, dbits=8)
    assert r.cmd(ewen(7)) == [0]
    for a, d in ((0, 0x00), (1, 0x81), (127, 0x7E), (64, 0xFF)):
        assert r.cmd(ins(OP_WRITE, a, d, **k)) == [0]
    assert r.cmd(ins(OP_READ, 0, count=2, **k), 2) == [0x00, 0x81]
    assert r.cmd(ins(OP_READ, 127, **k)) == [0x7E]
    assert r.dev.mem[64] == 0xFF and not r.dev.errors, r.dev.errors


def test_smallest_figures_seen_at_the_pads():
    """Every input time of Table 1-2, as the far end measured it, in ns, against
    the 2.5 V column and against a second vendor's 2.7 V column (1 MHz, 250 ns
    high and low; the Atmel AT93C46D sheet, Table 4-3)."""
    r = Rig()
    r.cmd(ewen())
    r.cmd(ins(OP_WRITE, 1, 0x5555))
    r.cmd(ins(OP_WRITE, 2, 0xAAAA))
    r.cmd(ins(OP_READ, 1, count=2), 2)
    r.cmd(ins(OP_ERASE, 1))
    assert not r.dev.errors, r.dev.errors
    assert r.dev.seen == {"tCSS": 750, "tCKH": 500, "tCKL": 500, "period": 1000, "tDIS": 500, "tDIH": 500,
                          "tCSH": 250, "tCSL": 500}, r.dev.seen
    tm = mw.LC_2V5
    for name, least in (("tCSS", tm.tcss), ("tCKH", tm.tckh), ("tCKL", tm.tckl), ("period", tm.period),
                        ("tDIS", tm.tdis), ("tDIH", tm.tdih), ("tCSH", tm.tcsh), ("tCSL", tm.tcsl)):
        assert r.dev.seen[name] >= least
    assert r.dev.seen["period"] >= 1000 and r.dev.seen["tCKH"] >= 250 and r.dev.seen["tCKL"] >= 250   # 1 MHz parts
    assert not mw.Eeprom93(tm=mw.LC_1V8).errors


def read_with(tm):
    dev = mw.Eeprom93(tm=tm, mem=[0xA5C3] * 64, twc=100e3)
    dev.ewen = True
    r = Rig(dev)
    return r.cmd(ins(OP_READ, 9))[0], r.cmd(ins(OP_WRITE, 9, 0x1111))[0]


def test_read_sample_point():
    """DO is read 22 clocks (458.3 ns) after the CLK pad rises: a device whose
    tPD is 458 ns reads right, one with 459 ns reads the complement the far
    end drives until then. The data sheet's maximum is 250 ns (400 at 1.8 V)."""
    assert read_with(mw.LC_2V5)[0] == 0xA5C3
    assert read_with(mw.LC_2V5._replace(tpd=400))[0] == 0xA5C3
    assert read_with(mw.LC_2V5._replace(tpd=458))[0] == 0xA5C3
    assert read_with(mw.LC_2V5._replace(tpd=459))[0] == 0x5A3C


def test_status_look_point():
    """The first look at DO is 58 clocks (1208.3 ns) after CS rises; tSV is at
    most 300 ns (500 at 1.8 V). A device that showed its status later than
    that would be taken for one that never started a cycle."""
    assert read_with(mw.LC_2V5._replace(tsv=500))[1] == 0
    assert read_with(mw.LC_2V5._replace(tsv=1208))[1] == 0
    assert read_with(mw.LC_2V5._replace(tsv=1209))[1] == NOBUSY


def test_poll_follows_a_full_length_cycle():
    """tWC at its 6 ms maximum: the reply comes when DO rises, not before."""
    dev = mw.Eeprom93()                       # twc = Table 1-2's 6 ms
    r = Rig(dev)
    r.cmd(ewen())
    assert r.cmd(ins(OP_WRITE, 3, 0xBEEF)) == [0]
    t_reply = r.now()
    assert 0 < t_reply - dev.t_done < 2000    # within 2 us of the device's ready
    assert dev.t_done - dev.log[-1][0] == 6e6
    assert r.cmd(ins(OP_READ, 3)) == [0xBEEF]
    assert not dev.errors, dev.errors


def test_stuck_busy_times_out_and_core_lives():
    dev = mw.Eeprom93(stuck_busy=True)
    r = Rig(dev)
    r.cmd(ewen())
    t0 = r.now()
    assert r.cmd(ins(OP_WRITE, 3, 0xBEEF)) == [TIMEOUT]
    waited = r.now() - t0
    assert 20.0e6 < waited < 20.1e6, waited   # 2 waits of 40001 ticks of 250 ns
    dev.t_done = 0                            # the device recovers
    assert r.cmd(ins(OP_READ, 3)) == [0xBEEF]
    assert not dev.errors, dev.errors


def test_short_timeout_build():
    dev = mw.Eeprom93(stuck_busy=True)
    r = Rig(dev, pn=3, pt=99)
    r.cmd(ewen())
    t0 = r.now()
    assert r.cmd(ins(OP_ERASE, 3)) == [TIMEOUT]
    waited = r.now() - t0
    assert 75e3 < waited < 100e3, waited      # 3 waits of 100 ticks of 250 ns, plus the instruction


def test_empty_socket_is_reported():
    """No device: DO sits at its pull-up. A READ reports the missing dummy 0,
    a WRITE the missing busy."""
    r = Rig(dev=None)
    assert r.cmd(ins(OP_READ, 0)) == [NODUMMY | 0xFFFF]
    assert r.cmd(ins(OP_READ, 0, count=2), 2) == [NODUMMY | 0xFFFF, 0xFFFF]
    assert r.cmd(ins(OP_WRITE, 0, 0)) == [NOBUSY]
    assert r.cmd(ewen()) == [0]               # nothing to check on an instruction with no answer


def test_rx_full_stalls_a_sequential_read_with_the_clock_low():
    dev = mw.Eeprom93(mem=[(i * 0x0101) ^ 0x8000 for i in range(64)])
    r = Rig(dev, drain=False)
    r.mh.push(0, ins(OP_READ, 0, count=64))
    for _ in range(40_000):
        r.step()
    c = r.mh.chip.cores[0]
    assert len(c.rxf) == 8 and c.stalled
    assert not (r.mh.chip.outputs()[0] >> (CLK - 8)) & 1
    r.drain = True
    for _ in range(80_000):
        r.step()
    assert r.rx == dev.mem
    assert not dev.errors, dev.errors


def test_far_end_rejects_a_fast_master():
    """The far end has teeth: the same firmware at a 41.7 ns tick (CLKDIV 2)
    breaks tCKH, tCKL, tDIS and tDIH, and the device says so."""
    r = Rig(clkdiv=2 << 8)
    r.cmd(ewen())
    seen = {e.split()[0] for e in r.dev.errors}
    assert {"tCKH", "tCKL", "tDIS", "tDIH", "period"} <= seen, seen


def test_far_end_catches_a_missing_poll():
    """Clocking a new instruction into a busy device is an error in the far
    end, so firmware that skipped the poll would be caught."""
    dev = mw.Eeprom93(twc=200e3)
    t = [0.0]

    def bit(cs, di):
        for clk in (0, 1):
            t[0] += 500
            dev.feed(t[0], cs, clk, di)

    def send(bits):
        for b in bits:
            bit(1, b)
        t[0] += 500
        dev.feed(t[0], 1, 0, 0)
        t[0] += 500
        dev.feed(t[0], 0, 0, 0)

    send([1, 0, 0, 1, 1, 0, 0, 0, 0])                        # EWEN
    send([1, 0, 1] + [0] * 6 + [1] * 16)                     # WRITE 0
    send([1, 1, 0] + [0] * 6)                                # READ 0 while busy
    assert any("busy" in e for e in dev.errors), dev.errors


@pytest.mark.parametrize("seed", range(3))
def test_random_operations(seed):
    rng = random.Random(seed)
    dev = mw.Eeprom93(twc=40e3)
    r = Rig(dev)
    ref, enabled = [0xFFFF] * 64, False
    for _ in range(60):
        k = rng.choice("wwwrrrseed")
        a, d = rng.randrange(64), rng.randrange(1 << 16)
        if k == "w":
            assert r.cmd(ins(OP_WRITE, a, d)) == [0 if enabled else NOBUSY]
            if enabled:
                ref[a] = d
        elif k == "r":
            n = rng.randrange(1, 5)
            assert r.cmd(ins(OP_READ, a, count=n), n) == [ref[(a + i) % 64] for i in range(n)]
        elif k == "s":
            assert r.cmd(ins(OP_ERASE, a)) == [0 if enabled else NOBUSY]
            if enabled:
                ref[a] = 0xFFFF
        elif k == "e":
            enabled = rng.random() < 0.7
            assert r.cmd(ewen() if enabled else ewds()) == [0]
        else:
            enabled = True
            assert r.cmd(ewen()) == [0]
    assert dev.mem == ref and not dev.errors, dev.errors
    assert dev.extra_clocks == 0
