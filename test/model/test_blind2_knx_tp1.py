"""knx_tp1 firmware on the cycle model against a bus and a peer device
written from public documents (knx_tp1_device.py), which see only the TX pin
and drive the RX pin as an analog-only transceiver would.
48 MHz project clock throughout. A frame with its acknowledge and the 50 bit
times before the next is about 20 ms, a million clocks, so most tests run the
divider 13 times faster (CLKDIV 8 + 3/256 instead of 104 + 43/256) and the bus
model scales its times by the same factor: the program counts ticks, so every
figure in ticks is the same. One test runs the real divider."""
import pathlib
import random
import sys

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import knx_tp1_device as kd
from blind2_rig import CLK_NS, couple, now_ns

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
TX, RX = 8, 16                          # uo0, ui0
ME, PEER, THIRD = 0x1105, 0x1201, 0x1307
FAST = 13


def program(address=ME):
    return asm.assemble((FW / "knx_tp1.pasm").read_text(), {"TX": TX, "RX": RX, **kd.address_defines(address)})


class Rig:
    def __init__(self, speed=FAST, clkdiv=None, drain=True):
        m = self.mh = ModelHost(ncores=3, nbanks=3)
        self.div = clkdiv or round(kd.CLKDIV / speed * 256)      # CLKDIV register value (INT << 8 | FRAC)
        m.apply(host.load_program(0, program(), clkdiv=self.div))
        m.write(sim.core_reg(0, sim.C_CRCCTRL), kd.CRCCTRL)
        # the bus runs at the rate the nominal divider would give, so a wrong divider shows
        self.bus = kd.Bus(speed=kd.CLKDIV * 256 / round(kd.CLKDIV / speed * 256))
        self.bit = self.bus.bit
        self.drain = drain
        self.words = []
        couple(m, self.before)
        m.start(1)

    def before(self):
        t = now_ns(self.mh)
        self.bus.feed(t - CLK_NS, self.mh.chip.outputs()[0] & 1)
        self.mh.ui = self.bus.rx(t)

    def now(self):
        return now_ns(self.mh)

    def run_bits(self, bits):
        for _ in range(int(bits * self.bit / CLK_NS)):
            self.mh.step()
            if self.drain and self.mh.chip.cores[0].rxf:
                self.words += self.mh.pop_all(0)

    def send(self, octets, wait53=None):
        for w in kd.tx_words(octets, wait53):
            self.mh.push(0, w)

    def records(self):
        recs, rest = kd.split_records(self.words)
        assert not rest, [hex(w) for w in rest]
        return recs

    def set_flag(self, mask):
        self.mh.write(sim.A_FSET, mask)


def frame_bits(n_octets):
    """Bit times a frame of n octets (check octet included) takes with its acknowledge."""
    return n_octets * 13 + 15 + 11


GROUP_WRITE = kd.l_data(ME, 0x0901, [0x00, 0x81], group=True, priority=3)


def test_send_at_the_real_divider():
    """CLKDIV 104 + 43/256: every figure in nanoseconds. A low-priority group
    write of 9 octets, acknowledged by a peer."""
    r = Rig(speed=1)
    assert r.div == (104 << 8) | 43
    peer = kd.Peer(r.bus, answer=kd.ACK)
    r.run_bits(51)                                   # the bus has been silent since reset
    r.send(GROUP_WRITE)
    r.run_bits(3 + frame_bits(len(GROUP_WRITE) + 1) + 6)
    (start, octets), = r.bus.dut_frames()
    assert not r.bus.errors, r.bus.errors
    assert octets == GROUP_WRITE + bytes([kd.check_octet(GROUP_WRITE)])
    tick = (104 + 43 / 256) * CLK_NS
    s = r.bus.seen
    assert all(abs(w - 16 * tick) < CLK_NS for w in s["pulse_ns"]), s          # 34.72 us for 35
    assert all(abs(g) < 2 * CLK_NS for g in s["grid_ns"]), s                    # bits on the 104.17 us grid
    assert all(abs(c - 13 * 48 * tick) < 2 * CLK_NS for c in s["char_ns"]), s   # 1354.2 us from start to start
    assert abs(48 * tick - kd.BIT_NS) / kd.BIT_NS < 2e-5                          # 104.168 us: 9599.9 bit/s
    rec, = r.records()
    assert rec.octets == octets and rec.good() and rec.own and not rec.lost
    assert rec.acked and rec.ack == kd.ACK and not rec.we_answered
    assert peer.answered and len(peer.answered) == 1


@pytest.mark.parametrize("n", [7, 8, 9, 12, 15, 16, 21, 22])
def test_send_every_length(n):
    """7 to 22 octets before the check octet: the shortest and longest standard frames."""
    rng = random.Random(n)
    r = Rig()
    kd.Peer(r.bus, answer=kd.ACK)
    frame = kd.l_data(ME, PEER, [rng.getrandbits(8) for _ in range(n - 6)], priority=rng.choice([0, 1, 2, 3]))
    assert len(frame) == n
    r.run_bits(51)
    r.send(frame)
    r.run_bits(4 + frame_bits(n + 1) + 6)
    (start, octets), = r.bus.dut_frames()
    assert not r.bus.errors, r.bus.errors
    assert octets == frame + bytes([kd.check_octet(frame)])
    rec, = r.records()
    assert rec.octets == octets and rec.count == n + 1 and rec.good() and rec.own and rec.ack == kd.ACK


@pytest.mark.parametrize("answer", [kd.NAK, kd.BUSY, None])
def test_the_answer_to_our_frame_is_reported(answer):
    r = Rig()
    kd.Peer(r.bus, answer=answer)
    frame = kd.l_data(ME, PEER, [0x00, 0x80], priority=0)
    r.run_bits(51)
    r.send(frame)
    r.run_bits(frame_bits(len(frame) + 1) + 10)
    rec, = r.records()
    assert rec.own and rec.good()
    assert (rec.acked, rec.ack) == ((True, answer) if answer is not None else (False, 0))
    assert not rec.we_answered


def receive(r, peer, frame, t_bits=5, extra=0, **fault):
    t0 = r.now() + t_bits * r.bit
    end = peer.send_at(t0, frame, **fault)
    r.run_bits(t_bits + frame_bits(len(frame) + 1) + 6 + extra)
    return end


def our_answer(r, end):
    """The character we drove after a frame that ended at `end`: (octet, bit times after the end)."""
    chars = [c for c in r.bus.dut_chars() if c[0] > end]
    assert len(chars) == 1, chars
    return chars[0][1], (chars[0][0] - end) / r.bit


def test_a_frame_for_us_is_acknowledged_on_time():
    """Addressed to our individual address, check octet right: ACK, 15 bit times after its last stop bit."""
    r = Rig()
    peer = kd.Peer(r.bus)
    frame = kd.l_data(PEER, ME, [0x00, 0x80, 0x12, 0x34])
    end = receive(r, peer, frame)
    octet, after = our_answer(r, end)
    assert octet == kd.ACK and not r.bus.errors, r.bus.errors
    assert abs(after - 15) * kd.BIT_NS < kd.PAUSE_TOL_NS, after
    rec, = r.records()
    assert rec.octets == peer.sent[0] and rec.good() and not rec.own and not rec.other
    assert rec.we_answered and rec.ack == kd.ACK


@pytest.mark.parametrize("fault,flag", [({"bad_check": True}, 0), ({"bad_parity_at": 6}, kd.F_ERR)])
def test_a_damaged_frame_for_us_gets_nak(fault, flag):
    r = Rig()
    peer = kd.Peer(r.bus)
    end = receive(r, peer, kd.l_data(PEER, ME, [0x00, 0x80, 0x55]), **fault)
    octet, after = our_answer(r, end)
    assert octet == kd.NAK and abs(after - 15) * kd.BIT_NS < kd.PAUSE_TOL_NS
    rec, = r.records()
    assert not rec.good() and rec.we_answered and rec.ack == kd.NAK
    assert rec.flags & kd.F_ERR == flag


@pytest.mark.parametrize("frame", [kd.l_data(PEER, THIRD, [0x00, 0x80]), kd.l_data(PEER, ME, [0x00, 0x80], group=True),
                                   kd.l_data(PEER, ME ^ 0x0100, [0, 0x80]), kd.l_data(PEER, ME ^ 0x0001, [0, 0x80])])
def test_a_frame_for_someone_else_is_reported_and_left_alone(frame):
    r = Rig()
    peer = kd.Peer(r.bus)
    receive(r, peer, frame)
    assert r.bus.dut == []                               # we never pulled the bus
    rec, = r.records()
    assert rec.octets == peer.sent[0] and rec.good() and rec.other and not rec.acked


def test_host_asks_for_an_acknowledge_of_a_group_frame():
    """The firmware knows one individual address. For group addresses the host
    decides, as with a TP-UART: it sets flag HACK while the frame is running."""
    r = Rig()
    peer = kd.Peer(r.bus)
    frame = kd.l_data(PEER, 0x0901, [0x00, 0x81], group=True)
    t0 = r.now() + 5 * r.bit
    end = peer.send_at(t0, frame)
    r.run_bits(5 + 13 * 6 + 5)                           # six octets have arrived: the host has the address
    assert len(r.words) == 2
    r.set_flag(kd.F_HACK)
    r.run_bits(13 * 3 + 15 + 11 + 6)
    octet, after = our_answer(r, end)
    assert octet == kd.ACK and abs(after - 15) * kd.BIT_NS < kd.PAUSE_TOL_NS
    rec, = r.records()
    assert rec.other and rec.we_answered and rec.flags & kd.F_HACK
    r.run_bits(50)
    end = receive(r, peer, frame)                        # the request does not outlive its frame
    assert not [c for c in r.bus.dut_chars() if c[0] > end]


def test_bus_access_waits_50_or_53_bit_times():
    """A frame handed over while another is on the bus starts 50 bit times after
    the acknowledge (system priority) or 53 (low priority), not sooner."""
    for priority, want in ((0, 50), (3, 53)):
        r = Rig()
        peer = kd.Peer(r.bus)
        theirs = kd.l_data(PEER, ME, [0x00, 0x80])
        t0 = r.now() + 5 * r.bit
        end = peer.send_at(t0, theirs)
        r.run_bits(20)
        ours = kd.l_data(ME, PEER, [0x00, 0x81], priority=priority)
        r.send(ours)
        r.run_bits(13 * 9 + 26 + 60 + frame_bits(9) + 5)
        chars = r.bus.dut_chars()
        ack_end = chars[0][0] + 11 * r.bit
        idle = (chars[1][0] - ack_end) / r.bit
        assert chars[0][1] == kd.ACK and want <= idle < want + 0.5, (priority, idle)
        recs = r.records()
        assert [x.own for x in recs] == [False, True] and recs[1].octets[:-1] == ours


def test_arbitration_lost_then_the_winner_is_received():
    """Both start together. The peer's source address has a 0 where ours has a
    1: we must stop at that bit, receive the peer's frame whole, acknowledge
    it (it is for us), tell the host, and keep the TX FIFO clean."""
    r = Rig()
    peer = kd.Peer(r.bus, start_skew_ns=3000.0)
    theirs = kd.l_data(0x1101, ME, [0x00, 0x80, 0x77], priority=3)
    ours = kd.l_data(ME, PEER, [0x00, 0x81, 1, 2, 3, 4, 5, 6, 7], priority=3)     # 15 octets: 4 words waiting
    peer.send_with(theirs)
    r.run_bits(51)
    r.send(ours)
    r.run_bits(5 + frame_bits(len(theirs) + 1) + 10)
    assert not peer.lost
    rec, = r.records()
    assert rec.lost and rec.own and rec.octets == peer.sent[0] and rec.good()
    assert rec.we_answered and rec.ack == kd.ACK
    # what we drove: two whole octets, the start of the third, then nothing but the acknowledge
    chars = r.bus.dut_chars()
    assert [c[1] for c in chars[:2]] == [ours[0], ours[1]] and len(chars) == 4 and chars[3][1] == kd.ACK
    assert r.mh.tx_level(0) == 0                          # the rest of our frame is gone
    r.send(ours)                                          # the host sends it again
    r.run_bits(55 + frame_bits(len(ours) + 1) + 5)
    recs = r.records()
    assert len(recs) == 2 and recs[1].own and not recs[1].lost and recs[1].octets[:-1] == ours


def test_arbitration_won():
    """The other way round: the peer withdraws, our frame is untouched."""
    r = Rig()
    peer = kd.Peer(r.bus, answer=kd.ACK, start_skew_ns=3000.0)
    peer.send_with(kd.l_data(0x1107, ME, [0x00, 0x80], priority=3))
    ours = kd.l_data(ME, PEER, [0x00, 0x81], priority=3)
    r.run_bits(51)
    r.send(ours)
    r.run_bits(5 + frame_bits(len(ours) + 1) + 10)
    assert peer.lost == [(2, 2)]                          # octet 2 (source low), data bit 1
    (start, octets), = r.bus.dut_frames()
    assert octets[:-1] == ours and not r.bus.errors, r.bus.errors
    rec, = r.records()
    assert rec.own and not rec.lost and rec.good() and rec.ack == kd.ACK


def test_priority_decides_arbitration_in_the_control_field():
    """A system-priority frame from the peer beats our low-priority one in the first octet."""
    r = Rig()
    peer = kd.Peer(r.bus, start_skew_ns=1000.0)
    peer.send_with(kd.l_data(0x11FF, THIRD, [0x00, 0x80], priority=0))
    r.run_bits(51)
    r.send(kd.l_data(ME, PEER, [0x00, 0x81], priority=3), wait53=False)
    r.run_bits(5 + frame_bits(9) + 10)
    rec, = r.records()
    assert rec.lost and rec.octets == peer.sent[0] and not rec.acked
    assert len(r.bus.dut_chars()) == 1                    # we got no further than the control field


def test_no_echo_is_reported_and_the_frame_dropped():
    """RX stuck low (a dead transceiver): our start pulse does not come back."""
    r = Rig()
    r.bus.stuck_rx = 0
    r.run_bits(51)
    r.send(kd.l_data(ME, PEER, [0x00, 0x81, 9, 9, 9]))
    r.run_bits(80)
    rec, = r.records()
    assert rec.count == 0 and rec.error and rec.own
    assert len(r.bus.dut) == 1 and r.mh.tx_level(0) == 0
    assert r.mh.chip.outputs()[0] & 1 == 0


def test_rx_fifo_overflow_is_flagged():
    """A host that reads nothing through two frames: 5 words of the first, then
    the second's 8 data words do not all fit in the 3 places left."""
    r = Rig(drain=False)
    peer = kd.Peer(r.bus)
    receive(r, peer, kd.l_data(PEER, THIRD, [0x00, 0x80]), extra=50)
    assert len(r.mh.chip.cores[0].rxf) == 5
    receive(r, peer, kd.l_data(PEER, THIRD, list(range(16))))
    words = []
    for _ in range(40):
        words += r.mh.pop_all(0)
        r.mh.step()
    first, _ = kd.split_records(words[:5])
    assert first[0].good() and not first[0].overflow
    end = words[-1]
    assert end & 0xFF == 0x80 and (end >> 16) & kd.F_OVF and end >> 24 == 23, hex(end)


def test_bus_model_has_teeth():
    """The same firmware with a divider 6 % slow: the bus model refuses its pulses."""
    r = Rig(clkdiv=round(kd.CLKDIV / FAST * 256 * 1.06))
    r.run_bits(60)
    r.send(GROUP_WRITE)
    r.run_bits(frame_bits(10) + 20)
    r.bus.dut_frames()
    assert any("pulse width" in e for e in r.bus.errors) and any("off the grid" in e for e in r.bus.errors), r.bus.errors


def test_program_size():
    assert len(program().words) == 225
