"""rdm_ctrl firmware on the cycle model (the release chip, 48 MHz) against
rdm_device.py: RDM responders on a DMX512 line, seen at the controller's
RS-485 transceiver pins and checked against ANSI E1.20-2010's tables.
docs/blind2/rdm.md."""
import pathlib
import sys

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import rdm_device as rd

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
NS = 1e9 / 48e6
TX, DE, RX = 8, 9, 16               # uo0, uo1, ui0
CTL = 0x7FF0000000C1                # the controller's UID (a prototyping manufacturer ID)
UID_A, UID_B = 0x7FF012345678, 0x7FF0F2345679


class Rig:
    def __init__(self, bus, clkdiv=None):
        self.bus = bus
        self.mh = mh = ModelHost(ncores=3, nbanks=3)
        self.prog = asm.assemble((FW / "rdm_ctrl.pasm").read_text(), {"TX": TX, "DE": DE, "RX": RX})
        mh.ui = 1
        mh.write(sim.A_POUT, 1 << TX)
        kw = {} if clkdiv is None else {"clkdiv": clkdiv}
        mh.apply(host.load_program(0, self.prog, **kw))
        mh.start(1)
        self.tn = 0

    def step(self):
        mh = self.mh
        t = mh.chip.cycle * NS
        uo = mh.chip.outputs()[0]
        self.bus.feed(t, (uo >> (TX - 8)) & 1, (uo >> (DE - 8)) & 1)
        mh.ui = self.bus.drive(t + NS - 0.001)
        mh.step()

    def raw(self, pkt, mode, gap=0, limit=2_000_000):
        """Send a packet (its checksum is the firmware's to add): (slots, flags, turnaround us)."""
        ws = rd.request_words(pkt[:-2], mode)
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
                    return rd.parse(got)
        raise AssertionError(f"no end word: {[hex(w) for w in got]}")

    def req(self, dest, cc, pid, pd=b"", mode=1, **kw):
        self.tn = (self.tn + 1) & 0xFF
        return self.raw(rd.packet(dest, CTL, self.tn, 1, cc, pid, pd), mode, **kw)

    def dub(self, lo, hi):
        return self.req(rd.BROADCAST, rd.CC_DISC, rd.PID_DUB, lo.to_bytes(6, "big") + hi.to_bytes(6, "big"), mode=2)


def test_words():
    assert len(Rig(rd.Bus()).prog.words) == 148


def test_get_set_and_every_figure():
    """GET, SET and GET of the DMX start address: the responder's packets
    come back whole with a good checksum, and every timing figure of the
    controller's side is the designed one, to the nanosecond."""
    r1 = rd.Responder(UID_A)
    bus = rd.Bus([r1])
    r = Rig(bus)
    s, f, ta = r.req(UID_A, rd.CC_GET, rd.PID_START_ADDRESS)
    assert f == 0 and s == r1.sent[0][3] and s[16] == rd.ACK and s[24:26] == b"\x00\x01"
    assert ta == 200.5                                         # the responder waited 200 us
    s, f, _ = r.req(UID_A, rd.CC_SET, rd.PID_START_ADDRESS, b"\x01\x2C")
    assert f == 0 and s == r1.sent[1][3] and r1.start_address == 300
    s, f, _ = r.req(UID_A, rd.CC_GET, rd.PID_START_ADDRESS)
    assert f == 0 and s[24:26] == b"\x01\x2C"
    s, f, _ = r.req(UID_A, rd.CC_GET, 0x8123)                  # a PID it does not know
    assert f == 0 and s[16] == rd.NACK_REASON
    assert not bus.errors, bus.errors
    assert [p[2][15] for p in bus.packets] == [1, 2, 3, 4]     # transaction numbers as sent
    assert bus.seen == {"break": (184000.0, 184000.0), "mab": (16000.0, 16000.0), "grid": (0.0, 0.0),
                        "interslot": (0.0, 0.0), "de_off": (0.0, 0.0),
                        "spacing_response": (200000.0, 200000.0)}, bus.seen
    # limits: BREAK 176..352 us, MAB 12..88 us, driver off within 88 us, next BREAK >= 176 us after the response


def test_discovery_of_two_responders_with_a_collision():
    """E1.20 7.3 run by the host with this firmware: un-mute all, branch the
    UID range, mute what answers alone. The first branch has both responders
    answering at once: that must come back as activity without a valid
    checksum, not as a UID."""
    a, b = rd.Responder(UID_A), rd.Responder(UID_B, delay_us=230.0)
    bus = rd.Bus([a, b])
    r = Rig(bus)
    s, f, ta = r.req(rd.BROADCAST, rd.CC_DISC, rd.PID_UNMUTE, mode=0)
    assert s == b"" and f == 0 and ta is None
    found, log = [], []

    def branch(lo, hi):
        while True:
            s, f, ta = r.dub(lo, hi)
            assert f & rd.F_DUB
            if f & rd.F_NONE:
                log.append((lo, hi, "none"))
                return
            d = rd.dub_decode(s) if f == rd.F_DUB else None
            if d and d[1]:
                log.append((lo, hi, "uid"))
                s2, f2, _ = r.req(d[0], rd.CC_DISC, rd.PID_MUTE)
                assert f2 == 0 and s2[20] == 0x11
                found.append(d[0])
                continue
            log.append((lo, hi, "collision"))
            mid = (lo + hi) // 2
            branch(lo, mid)
            branch(mid + 1, hi)
            return
    lo, hi = 0x7FF000000000, 0x7FF0FFFFFFFF
    branch(lo, hi)
    assert found == [UID_A, UID_B]
    assert [k for _, _, k in log] == ["collision", "uid", "none", "uid", "none"], log
    assert a.muted and b.muted and not bus.errors, bus.errors
    assert bus.seen["spacing_discovery"][0] >= 5.8e6 and bus.seen["spacing_discovery"][1] < 5.83e6
    assert bus.seen["spacing_broadcast"] == (186000.0, 186000.0)
    assert bus.seen["de_off"] == (0.0, 0.0)


@pytest.mark.parametrize("pre", [0, 1, 7])
def test_discovery_response_preamble(pre):
    """7.5: 'The controller shall be able to process response packets with
    0 - 7 bytes of preamble.'"""
    bus = rd.Bus([rd.Responder(UID_A, preamble=pre)])
    s, f, ta = Rig(bus).dub(0, 0xFFFFFFFFFFFE)
    assert f == rd.F_DUB and rd.dub_decode(s) == (UID_A, True) and len(s) == pre + 17


def test_discovery_response_faults():
    """Eight preamble slots, a wrong encoded checksum, a response cut after
    10 slots, a stop bit low: each ends with a flag, none as a valid UID."""
    for kw, flag in (({"preamble": 8}, rd.F_FMT), ({"fault": "cs"}, rd.F_CS),
                     ({"fault": "cut", "fault_at": 10}, rd.F_SHORT), ({"fault": "stop", "fault_at": 12}, rd.F_FRAME)):
        bus = rd.Bus([rd.Responder(UID_A, **kw)])
        s, f, ta = Rig(bus).dub(0, 0xFFFFFFFFFFFE)
        assert f & flag and f & rd.F_DUB, (kw, hex(f))
        assert not bus.errors, bus.errors


@pytest.mark.parametrize("fault,at,flag", [
    ("cs", 0, rd.F_CS), ("none", 0, rd.F_NONE), ("short_break", 0, rd.F_BREAK), ("long_break", 0, rd.F_BREAK),
    ("stop", 9, rd.F_FRAME), ("cut", 12, rd.F_SHORT)])
def test_faulty_response_is_reported(fault, at, flag):
    """Each fault is reported in the end word; the next request starts no
    earlier than Table 3-2 allows and works."""
    r1 = rd.Responder(UID_A, fault=fault, fault_at=at)
    bus = rd.Bus([r1])
    r = Rig(bus)
    s, f, ta = r.req(UID_A, rd.CC_GET, rd.PID_START_ADDRESS)
    assert f & flag, (fault, hex(f))
    r1.fault = None
    s, f, ta = r.req(UID_A, rd.CC_GET, rd.PID_START_ADDRESS)
    assert f == 0 and s == r1.sent[-1][3]
    assert not bus.errors, bus.errors
    if fault == "none":
        assert bus.seen["spacing_lost"] == (3011000.0, 3011000.0)      # >= 3.0 ms


@pytest.mark.parametrize("delay,gap,err", [(176.0, 0.0, 0.0), (2700.0, 0.0, 0.0), (300.0, 150.0, 0.0),
                                           (300.0, 0.0, 0.015), (300.0, 0.0, -0.015)])
def test_responder_at_the_edges_of_its_timing(delay, gap, err):
    """A response 176 us or 2.7 ms after our packet (at the controller,
    Table 3-2 allows up to 2.8 ms), slots 150 us apart, bit time 1.5 % off."""
    r1 = rd.Responder(UID_A, delay_us=delay, interslot_us=gap, bit_err=err)
    bus = rd.Bus([r1])
    s, f, ta = Rig(bus).req(UID_A, rd.CC_GET, rd.PID_DEVICE_INFO)
    assert f == 0 and s == r1.sent[0][3] and len(s) == 45
    assert delay <= ta <= delay + 1.0
    assert not bus.errors, bus.errors


def test_response_after_the_window_is_a_missing_response():
    r1 = rd.Responder(UID_A, delay_us=2900.0)
    s, f, ta = Rig(rd.Bus([r1])).req(UID_A, rd.CC_GET, rd.PID_START_ADDRESS)
    assert f == rd.F_NONE and s == b""


def test_late_host_stretches_the_mark_between_slots():
    """Data words 400 us apart: mark between slots, inside Table 3-1's 2 ms;
    the packet is still good and the BREAK and MAB do not move."""
    r1 = rd.Responder(UID_A)
    bus = rd.Bus([r1], echo=False)
    s, f, ta = Rig(bus).req(UID_A, rd.CC_GET, rd.PID_START_ADDRESS, gap=19200)
    assert f == 0 and s == r1.sent[0][3]
    assert not bus.errors and bus.seen["interslot"][1] > 100e3 and bus.seen["mab"] == (16000.0, 16000.0)


def test_far_end_rejects_a_short_break():
    """The far end has teeth: the same program at twice the tick rate sends a
    92 us BREAK and 2 us bits, and the line model says so."""
    bus = rd.Bus([rd.Responder(UID_A)])
    r = Rig(bus, clkdiv=12 << 8)
    r.req(UID_A, rd.CC_GET, rd.PID_START_ADDRESS)
    assert any(e.startswith("BREAK 92000") for e in bus.errors), bus.errors
