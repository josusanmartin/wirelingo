"""The two-core Ethernet echo at 48 MHz with the SPI host idle (model).

firmware/eth10_48_echo_rx.pasm (core 1) chooses its sampling phase from
sixteen preamble edges, checks a 64-byte request (EtherType, a field against
a threshold, the FCS, the quiet line after it) and hands the field to
firmware/eth10_48_echo_tx.pasm (core 2), which sends a 64-byte reply with
the field and an FCS it computes. Core 0 and the line unit are not used.

Both programs are generated (pe.eth48). They run here on the cycle model,
against a sender in continuous time, and what the calibrated receiver does
and does not tolerate is measured and asserted.
"""
import pathlib
import random

import pytest

from pe import asm, eth48, ethsim, host, sim
from pe.modelhost import ModelHost
from pe.profile import PKG3
from test_eth10_48 import line_edges

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
RX_CORE, TX_CORE = 1, 2
DEFS = {"RX": eth48.ECHO_RX_PIN, "F_REQ": eth48.ECHO_FLAG, "F_ACK": eth48.ECHO_ACK}
SETTLE_NS = 80_000          # the reply (10 us after the request, 58 us long) and a gap


class Echo:
    def __init__(self):
        self.mh = mh = ModelHost(ncores=3, nbanks=3)
        self.wire = ethsim.Wire(mh, eth48.CLOCK_HZ)
        self.trace = []
        step = mh.chip.step

        def traced(*a, **kw):
            step(*a, **kw)
            self.trace.append(mh.chip.outputs()[0] & 3)
        mh.chip.step = traced
        rx = asm.assemble((FW / "eth10_48_echo_rx.pasm").read_text(), DEFS)
        tx = asm.assemble((FW / "eth10_48_echo_tx.pasm").read_text(), DEFS)
        self.sizes = len(rx.words), len(tx.words)
        owners = {p: RX_CORE for p in range(eth48.ECHO_BYTE_PINS, eth48.ECHO_BYTE_PINS + 8)}
        owners.update({eth48.ECHO_TX_PIN: TX_CORE, eth48.ECHO_TX_PIN + 1: TX_CORE})
        mh.apply(host.pin_owner_writes(owners, profile=PKG3))
        mh.apply(host.load_program(RX_CORE, rx, profile=PKG3, in_pins=eth48.ECHO_RX_PIN,
                                   out_pins=(eth48.ECHO_BYTE_PINS, 8)))
        mh.apply(host.load_program(TX_CORE, tx, profile=PKG3, side_pins=eth48.ECHO_TX_PIN,
                                   in_pins=eth48.ECHO_BYTE_PINS))
        mh.apply(eth48.crc_writes(RX_CORE, eth48.RX_CRC) + eth48.crc_writes(TX_CORE, eth48.TX_CRC))
        mh.push(RX_CORE, eth48.ECHO_THRESHOLD)
        mh.start((1 << RX_CORE) | (1 << TX_CORE))
        for op in ("write", "snap", "commit", "cancel", "read", "push", "pop_all", "apply", "start"):
            setattr(mh, op, self._refuse(op))       # the host port is idle from here on
        mh.step(600)

    @staticmethod
    def _refuse(op):
        def f(*a, **kw):
            raise AssertionError(f"host transport used during the exchange: {op}")
        return f

    def request(self, raw, offset_ns=0.0, jitter=0.0, ppm=0.0, seed=0, extreme=False, pulse_after_ns=None):
        """Drive one request whose first edge is `offset_ns` after a clock edge,
        wait for the reply to finish. Returns (reply bytes or None, ns from the
        request's return to idle to the reply's first driven clock)."""
        w, mh = self.wire, self.mh
        mh.step(1)
        t0 = (mh.chip.cycle + 20) * w.clk + offset_ns
        e = line_edges(eth48.wire_bits(raw), t0, jitter, ppm, random.Random(seed), extreme)
        if pulse_after_ns is not None:
            e += [(e[-1][0] + pulse_after_ns, 1), (e[-1][0] + pulse_after_ns + 100.0, 0)]
        w.edges, w.i = w.edges[w.i:] + e, 0
        end = e[-1][0] if pulse_after_ns is None else e[-3][0]
        start, n = len(self.trace), len(w.bursts)
        while w.now_ns() < e[-1][0] + SETTLE_NS:
            mh.step()
        if len(w.bursts) == n:
            assert not any(self.trace[start:])
            return None, None
        assert len(w.bursts) == n + 1
        burst = w.bursts[-1]
        bits, _ = ethsim.manchester_decode(burst.edges)
        reply = ethsim.frame_from_bits(bits)
        eth48.check_tx(self.trace[start:], reply, eth48.TP_IDL_CLOCKS)     # every clock on the schedule
        return reply, burst.t0 - end


def test_sizes_and_generated_sources():
    """Both programs are what their generators print; the receiver fills its bank."""
    for name, source in (("echo_rx", eth48.echo_rx_source), ("echo_tx", eth48.echo_tx_source)):
        assert (FW / f"eth10_48_{name}.pasm").read_text() == source()
    e = Echo()
    assert e.sizes == (256, 246)


def test_echo_accepts_and_rejects():
    """Nominal rate, no jitter: a request is answered with its own field and a
    good FCS 9.6 to 10.5 us after it ends; six kinds of bad request are not
    answered. The first edge falls at five different phases of the clock."""
    e = Echo()
    ok = eth48.echo_request(2000)
    for i, field in enumerate((2000, eth48.ECHO_THRESHOLD, 0xFFFF, 0x1234, 0x8001, 0x55AA)):
        reply, gap = e.request(eth48.echo_request(field, fill=i), offset_ns=4.0 * i)
        assert reply == eth48.echo_reply(field), hex(field)
        assert 9600 <= gap < 10_500, gap
    bad = {
        "below the threshold": eth48.echo_request(999),
        "another EtherType": eth48.echo_request(2000, ethertype=0x0800),
        "bad FCS": ok[:-1] + bytes([ok[-1] ^ 1]),
        "63 bytes": eth48.echo_request(2000, size=63),
        "an extra byte": ok + b"\x00",
    }
    for what, raw in bad.items():
        assert e.request(raw) == (None, None), what
    assert e.request(ok, pulse_after_ns=2000.0) == (None, None)       # activity in the 9.6 us gap
    # a carrier that stops after one pulse lets the preamble waits expire
    w = e.wire
    t = w.now_ns() + 500
    w.edges, w.i = w.edges[w.i:] + [(t, 1), (t + 100.0, 0)], 0
    e.mh.step(1000)
    assert e.request(ok)[0] == eth48.echo_reply(2000)                 # and it still answers


OFFSETS_NS = (0.0, 4.0, 8.0, 12.0, 16.0, 20.0)


def answered(e, jitter, extreme=False, ppm=100, seeds=3):
    """Requests at +ppm and -ppm, six phases of the clock and `seeds` jitter
    seeds each: (answered, sent). A request the receiver misses gets no reply,
    never a wrong one (Echo.request compares the reply with the schedule)."""
    ok = n = 0
    for p in (-ppm, ppm):
        for s in range(seeds):
            for i, off in enumerate(OFFSETS_NS):
                field = 0x4000 + 64 * s + i
                reply, _ = e.request(eth48.echo_request(field, fill=i + 7 * s), offset_ns=off, jitter=jitter,
                                     ppm=p, seed=2000 + 10 * s + i, extreme=extreme)
                assert reply in (None, eth48.echo_reply(field))
                ok += reply is not None
                n += 1
    return ok, n


@pytest.mark.parametrize("jitter,extreme,want", [
    (4.0, False, 36), (6.0, False, 34), (8.0, False, 28), (13.5, False, 12), (8.0, True, 31), (13.5, True, 2)])
def test_echo_jitter(jitter, extreme, want):
    """What the calibrated receiver tolerates, measured (model): 36 64-byte
    requests at +-100 ppm per row, fixed seeds, so the counts are exact. Every
    request is answered up to +-4 ns of edge jitter; beyond that it loses a
    few, and about a third still get through at 802.3's +-13.5 ns (uniform)."""
    got = answered(Echo(), jitter, extreme)
    print(f"+-{jitter:g} ns{', every edge at the extreme' if extreme else ''}: {got[0]}/{got[1]} answered")
    assert got == (want, 36)


def test_echo_at_200_ppm_and_full_jitter():
    """+-200 ppm with +-13.5 ns, the line unit receiver's regression figure at
    50 MHz: the fixed schedule drifts 11.6 ns over the frame on top of the
    jitter, and nothing gets through."""
    assert answered(Echo(), 13.5, ppm=200, seeds=1) == (0, 12)
