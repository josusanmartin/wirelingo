"""nrf24_spi firmware on the cycle model against a far end written from the
nRF24L01+ product specification (nrf24_device.py), which sees only pad levels.
docs/blind2/nrf24.md. 48 MHz, CLKDIV 2 (a 41.7 ns tick)."""
import pathlib
import random
import sys

from pe import asm, host, isa, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import nrf24_device as nrf

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
CLK_NS = 1e9 / 48e6
TICK = 2 * CLK_NS
CSN, SCK, MOSI, CE, MISO, IRQ = 8, 9, 10, 11, 16, 17      # uo0..uo3, ui0, ui1


def load(ito=0):
    return asm.assemble((FW / "nrf24_spi.pasm").read_text(), {"CSN": CSN, "CE": CE, "IRQ": IRQ, "ITO": ito})


class Rig:
    def __init__(self, dev=None, ito=0, clkdiv=2 << 8, pull=1):
        self.mh = ModelHost(ncores=3, nbanks=3)
        self.dev = dev or nrf.Nrf24()
        self.pull = pull
        self.mh.apply(host.load_program(0, load(ito), side_pins=SCK, in_pins=MISO, out_pins=(MOSI, 1), clkdiv=clkdiv))
        self.mh.write(sim.A_POUT, 1 << CSN)          # CSN high before the core runs
        self.mh.start(1)
        self.core = self.mh.chip.cores[0]
        self.rx = []
        self.hold_rx = False
        self.log = {"csn": [], "sck": [], "ce": [], "irq": []}

    def t(self):
        return self.mh.chip.cycle * CLK_NS

    def step(self):
        m = self.mh
        t = self.t()
        uo, _, _ = m.chip.outputs()
        csn, sck, mosi, ce = uo & 1, (uo >> 1) & 1, (uo >> 2) & 1, (uo >> 3) & 1
        self.dev.feed(t, csn, sck, mosi, ce)
        edge = t + CLK_NS - 0.001          # what the far end shows at this cycle's closing edge
        v, oe = self.dev.drive(edge)
        irq = self.dev.irq(edge)
        for k, lv in (("csn", csn), ("sck", sck), ("ce", ce), ("irq", irq)):
            if not self.log[k] or self.log[k][-1][1] != lv:
                self.log[k].append((t, lv))
        m.ui = (v if oe else self.pull) | (irq << 1)
        m.step()
        if not self.hold_rx:
            while self.core.rxf:
                self.rx.append(self.core.rxf.pop(0))

    def run(self, ns):
        for _ in range(int(ns / CLK_NS)):
            self.step()

    def send(self, words, limit=2_000_000):
        """Queue op words (waiting for FIFO room, as a host does)."""
        words = list(words)
        for _ in range(limit):
            if not words:
                return
            if len(self.core.txf) < 8:
                self.core.txf.append(words.pop(0))
            self.step()
        raise AssertionError("TX stuck")

    def take(self, n, limit=6_000_000):
        for _ in range(limit):
            if len(self.rx) >= n:
                out, self.rx = self.rx[:n], self.rx[n:]
                return out
            self.step()
        raise AssertionError(f"{len(self.rx)} of {n} reply words")

    def cmd(self, c, data=b"", read=0, flags=0):
        """One op: (status word, bytes read)."""
        self.send(nrf.op(c, data, read, flags))
        return nrf.unpack(self.take(nrf.nwords(read)), read)


def test_fits_and_uses_v02_words_only():
    p = load()
    assert len(p.words) == 71
    assert not {isa.v03_feature(w) for w in p.words} - {None}


def test_status_comes_back_on_the_command_byte():
    """Table 20's reset STATUS (0x0E: RX FIFO empty) on a NOP, a write and a read."""
    r = Rig()
    assert r.cmd(nrf.NOP) == (0x0E, b"")
    assert r.cmd(nrf.W_REGISTER | 0x05, b"\x4c") == (0x0E, b"")
    assert r.cmd(nrf.R_REGISTER | 0x05, read=1) == (0x0E, b"\x4c")
    assert [(c, d, n) for _, c, d, n in r.dev.frames] == [(0xFF, b"", 0), (0x25, b"\x4c", 0), (0x05, b"", 1)]
    assert not r.dev.errors, r.dev.errors


def test_registers_reset_values_and_five_byte_addresses():
    r = Rig()
    assert r.cmd(nrf.R_REGISTER | nrf.CONFIG, read=1)[1] == b"\x08"
    assert r.cmd(nrf.R_REGISTER | nrf.FIFO_STATUS, read=1)[1] == b"\x11"
    assert r.cmd(nrf.R_REGISTER | nrf.TX_ADDR, read=5)[1] == b"\xe7" * 5
    addr = bytes([0x11, 0x22, 0x33, 0x44, 0x55])                 # LSByte first on the wire
    r.cmd(nrf.W_REGISTER | nrf.TX_ADDR, addr)
    r.cmd(nrf.W_REGISTER | nrf.RX_ADDR_P0, addr[:1])             # "leaving the unwritten MSByte(s) unchanged"
    assert r.cmd(nrf.R_REGISTER | nrf.TX_ADDR, read=5)[1] == addr
    assert r.cmd(nrf.R_REGISTER | nrf.RX_ADDR_P0, read=5)[1] == b"\x11" + b"\xe7" * 4
    assert bytes(r.dev.reg5[nrf.TX_ADDR]) == addr
    for a in range(0x11, 0x17):
        v = 1 + (a * 7) % 32
        r.cmd(nrf.W_REGISTER | a, bytes([v]))
        assert r.cmd(nrf.R_REGISTER | a, read=1)[1] == bytes([v]) and r.dev.reg[a] == v
    assert not r.dev.errors, r.dev.errors


def test_spi_figures_at_the_pads():
    """The smallest figures the far end saw, with ops queued back to back,
    against Table 22's limits and the exact values the header gives."""
    r = Rig()
    words = []
    rng = random.Random(24)
    for _ in range(6):
        words += nrf.op(nrf.W_REGISTER | nrf.TX_ADDR, bytes(rng.randrange(256) for _ in range(5)))
        words += nrf.op(nrf.R_REGISTER | nrf.TX_ADDR, read=5)
        words += nrf.op(nrf.NOP)
    r.send(words)
    r.take(6 * (1 + 3 + 1))
    r.cmd(nrf.W_REGISTER | nrf.CONFIG, b"\x0a")
    r.cmd(nrf.W_TX_PAYLOAD, b"\x55" * 4, flags=nrf.CE_PULSE)
    r.cmd(nrf.NOP, flags=nrf.WAIT_IRQ)
    assert not r.dev.errors, r.dev.errors
    s = r.dev.seen
    print(f"\nnRF24 SPI figures at the pads, ns: { {k: round(v, 1) for k, v in s.items()} }")
    assert s["Tcl"] >= nrf.T_CL and s["Tch"] >= nrf.T_CH and s["period"] >= nrf.T_PERIOD
    assert s["Tdc"] >= nrf.T_DC and s["Tdh"] >= nrf.T_DH and s["Tcc"] >= nrf.T_CC and s["Tcch"] >= nrf.T_CCH
    assert s["Tcwh"] >= nrf.T_CWH and s["Thce"] >= nrf.T_HCE
    ticks = {k: round(v / TICK, 3) for k, v in s.items()}
    assert ticks == {"Tcc": 6, "Tdc": 3, "Tch": 2, "Tcl": 3, "period": 5, "Tdh": 2, "Tcch": 2, "Tcwh": 14,
                     "Thce": 260}, ticks


def test_every_payload_length_out_and_back():
    """W_TX_PAYLOAD of 1..32 bytes arrives whole at the far end; a payload of
    each length put in its RX FIFO is read back whole (R_RX_PL_WID, then
    R_RX_PAYLOAD), so every word padding is used in both directions."""
    r = Rig()
    rng = random.Random(1)
    for n in range(1, 33):
        p = bytes(rng.randrange(256) for _ in range(n))
        st, _ = r.cmd(nrf.W_TX_PAYLOAD, p)
        assert not st & (nrf.NO_DEVICE | nrf.IRQ_TIMEOUT)
        assert r.dev.txf[-1] == p
        r.cmd(nrf.FLUSH_TX)
        assert not r.dev.txf
        assert r.dev.deliver(p, pipe=n % 6)
        st, wid = r.cmd(nrf.R_RX_PL_WID, read=1)
        assert wid == bytes([n]) and (st >> 1) & 7 == n % 6 and st & nrf.RX_DR
        assert r.cmd(nrf.R_RX_PAYLOAD, read=n)[1] == p
        st, _ = r.cmd(nrf.W_REGISTER | nrf.STATUS, bytes([nrf.RX_DR]))
        assert (r.cmd(nrf.NOP)[0] >> 1) & 7 == 7                 # RX FIFO empty again
    assert not r.dev.errors, r.dev.errors


def test_transmit_with_ce_pulse_and_irq():
    """The host queues a whole transmission: payload with a CE pulse, a NOP
    that waits for IRQ, the STATUS write that clears TX_DS. The far end sends
    the payload 'on air' only for a CE pulse of 10 us or more."""
    r = Rig(ito=1)
    r.cmd(nrf.W_REGISTER | nrf.CONFIG, b"\x0a")                  # PWR_UP, PTX
    p = bytes(range(32))
    r.send(nrf.op(nrf.W_TX_PAYLOAD, p, flags=nrf.CE_PULSE) + nrf.op(nrf.NOP, flags=nrf.WAIT_IRQ)
           + nrf.op(nrf.W_REGISTER | nrf.STATUS, bytes([nrf.TX_DS])) + nrf.op(nrf.NOP))
    st = [w for w in r.take(4)]
    assert st[0] == 0x0E                                          # before: nothing pending
    assert st[1] == 0x0E | nrf.TX_DS                              # after IRQ: data sent
    assert st[3] == 0x0E                                          # cleared
    assert [x[1] for x in r.dev.sent] == [p]
    assert r.dev.ce_pulses and min(r.dev.ce_pulses) >= nrf.T_HCE
    # IRQ: low from the end of the transmission until the STATUS write
    irq = r.log["irq"]
    assert [lv for _, lv in irq] == [1, 0, 1]
    # the NOP's CSN fall follows IRQ's fall by the synchroniser and a few ticks
    csn_falls = [t for t, lv in r.log["csn"] if lv == 0]
    after = [t for t in csn_falls if t >= irq[1][0]]
    print(f"\nIRQ low to CSN low: {after[0] - irq[1][0]:.0f} ns")
    assert after[0] - irq[1][0] <= 6 * TICK
    assert not r.dev.errors, r.dev.errors


def test_max_rt_is_passed_to_the_host():
    """No acknowledgement: the far end raises MAX_RT after its retries. The
    status word after the IRQ wait carries it, and the payload is still in
    the TX FIFO until the host flushes it."""
    r = Rig(nrf.Nrf24(ack=False, t_air=100_000.0), ito=2)
    r.cmd(nrf.W_REGISTER | nrf.CONFIG, b"\x0a")
    r.cmd(nrf.W_REGISTER | nrf.SETUP_RETR, b"\x01")              # 250 us, 1 retransmit
    r.cmd(nrf.W_TX_PAYLOAD, b"lost", flags=nrf.CE_PULSE)
    st, _ = r.cmd(nrf.NOP, flags=nrf.WAIT_IRQ)
    assert st & nrf.MAX_RT and not st & nrf.TX_DS and not st & nrf.IRQ_TIMEOUT
    assert r.dev.lost and not r.dev.sent and r.dev.txf == [b"lost"]
    r.cmd(nrf.FLUSH_TX)
    r.cmd(nrf.W_REGISTER | nrf.STATUS, bytes([nrf.MAX_RT]))
    assert r.cmd(nrf.R_REGISTER | nrf.FIFO_STATUS, read=1) == (0x0E, b"\x11")
    assert not r.dev.errors, r.dev.errors


def test_receive_on_irq():
    """PRX: CE raised and left high; the read of the payload is queued behind
    an IRQ wait and runs when a payload arrives, with no host round trip."""
    r = Rig(ito=3)
    r.cmd(nrf.W_REGISTER | nrf.RX_PW_P0, b"\x06")
    r.cmd(nrf.W_REGISTER | nrf.CONFIG, b"\x0b", flags=nrf.CE_HIGH)          # PWR_UP, PRX; then CE high
    r.send(nrf.op(nrf.R_RX_PAYLOAD, read=6, flags=nrf.WAIT_IRQ)
           + nrf.op(nrf.W_REGISTER | nrf.STATUS, bytes([nrf.RX_DR]), flags=nrf.CE_LOW)
           + nrf.op(nrf.NOP, flags=nrf.CE_HIGH))
    r.run(1.5e6)
    assert not r.rx and r.log["ce"][-1][1] == 1                  # waiting, CE high
    r.dev.deliver(b"hello!", pipe=0)
    st, data = nrf.unpack(r.take(3), 6)
    assert data == b"hello!" and st & nrf.RX_DR and (st >> 1) & 7 == 0
    r.take(2)
    assert r.cmd(nrf.NOP)[0] == 0x0E and r.dev.irq(r.t()) == 1
    assert r.log["ce"][-1][1] == 1                               # listening again
    assert r.dev.seen["Tpece2csn"] >= nrf.T_PECE2CSN
    assert not r.dev.errors, r.dev.errors


def test_irq_timeout_is_reported_and_nothing_is_sent():
    """IRQ never falls: after (ITO + 1) * 65536 ticks the reply is the
    time-out word, the command is not sent, and the next op runs."""
    r = Rig(ito=1)
    n = len(r.dev.frames)
    t0 = r.t()
    r.send(nrf.op(nrf.R_RX_PAYLOAD, read=4, flags=nrf.WAIT_IRQ))
    assert r.take(1) == [nrf.IRQ_TIMEOUT]          # the status word alone: no data words follow
    waited = r.t() - t0
    assert len(r.dev.frames) == n and len(r.log["csn"]) == 1
    assert 2 * 65536 * TICK < waited < 2 * 65536 * TICK + 40 * TICK, waited
    assert r.cmd(nrf.NOP) == (0x0E, b"")
    assert not r.dev.errors, r.dev.errors


def test_missing_radio_is_reported_with_a_pull_up_only():
    """Nothing drives MISO. Pulled up, STATUS reads 0xFF, whose bit 7 the chip
    never sets: the reply says no device. Pulled down it reads 0x00, a
    possible STATUS, and nothing can tell."""
    r = Rig(nrf.Nrf24(present=False), pull=1)
    assert r.cmd(nrf.NOP) == (0xFF | nrf.NO_DEVICE, b"")
    assert r.cmd(nrf.R_REGISTER | nrf.CONFIG, read=1) == (0xFF | nrf.NO_DEVICE, b"\xff")
    r = Rig(nrf.Nrf24(present=False), pull=0)
    assert r.cmd(nrf.NOP) == (0x00, b"")


def test_tx_fifo_full_and_flush():
    r = Rig()
    for i in range(3):
        r.cmd(nrf.W_TX_PAYLOAD, bytes([i]) * 5)
    st, fs = r.cmd(nrf.R_REGISTER | nrf.FIFO_STATUS, read=1)
    assert st & nrf.TX_FULL and fs == b"\x21"                    # TX_FULL, RX_EMPTY
    r.cmd(nrf.FLUSH_TX)
    assert r.cmd(nrf.R_REGISTER | nrf.FIFO_STATUS, read=1) == (0x0E, b"\x11")
    assert not r.dev.errors, r.dev.errors


def test_a_full_rx_fifo_stretches_the_frame_with_sck_low():
    """The host does not read: a 32-byte read fills the 8-word RX FIFO and the
    frame waits with CSN low and SCK low, then finishes intact."""
    r = Rig()
    p = bytes(range(100, 132))
    r.dev.deliver(p)
    r.hold_rx = True
    r.send(nrf.op(nrf.NOP) + nrf.op(nrf.R_RX_PAYLOAD, read=32) + nrf.op(nrf.NOP))
    r.run(300e3)
    assert len(r.core.rxf) == 8 and r.core.stalled
    assert r.log["csn"][-1][1] == 0 and r.log["sck"][-1][1] == 0
    r.hold_rx = False
    assert r.take(1) == [nrf.RX_DR]                # RX_P_NO = 0: the payload waits in pipe 0
    assert nrf.unpack(r.take(9), 32) == (nrf.RX_DR, p)
    assert r.take(1) == [0x0E | nrf.RX_DR] and not r.dev.rxf        # read: the payload is gone, RX FIFO empty
    assert not r.dev.errors, r.dev.errors


def test_sample_point():
    """MISO is read 83 ns after the SCK fall's pad edge (4 clocks): a far end
    with Tcd 80 ns reads right, one with 90 ns does not. Table 22's maximum
    is 55 ns (58 ns at 10 pF)."""
    for t_cd, good in ((55.0, True), (80.0, True), (90.0, False)):
        r = Rig(nrf.Nrf24(t_cd=t_cd))
        r.cmd(nrf.W_REGISTER | nrf.TX_ADDR, b"\xa5\x5a\xc3\x3c\x0f")
        assert (r.cmd(nrf.R_REGISTER | nrf.TX_ADDR, read=5)[1] == b"\xa5\x5a\xc3\x3c\x0f") == good, t_cd


def test_clkdiv_1_is_too_fast_for_miso():
    """Teeth, and the limit on SCK: the same program at CLKDIV 1 clocks at
    9.6 MHz, inside Table 22 for SCK itself, but reads MISO 41.7 ns after the
    fall, before Tcd; and its CE pulse is 5.4 us. The far end catches both."""
    r = Rig(clkdiv=1 << 8)
    r.cmd(nrf.W_REGISTER | nrf.CONFIG, b"\x0a")
    assert r.cmd(nrf.R_REGISTER | nrf.CONFIG, read=1)[1] != b"\x0a"
    assert not [e for e in r.dev.errors if "Tc" in e or "period" in e]
    r.cmd(nrf.W_TX_PAYLOAD, b"x", flags=nrf.CE_PULSE)
    r.run(20e3)
    assert any("CE high" in e for e in r.dev.errors) and not r.dev.sent
