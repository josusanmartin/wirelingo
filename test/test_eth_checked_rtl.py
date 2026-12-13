"""Load over quad SPI, stop using the host, and observe BUSY and both TD pins."""
import os
from pathlib import Path
import random
import sys

import cocotb
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer, ValueChange, with_timeout
from cocotb.utils import get_sim_time

from pe import ethchecked, ethsim, host, sim
from test import BUILD_ID, CLK_NS, QuadSpi, setup
from test_eth_stack_rtl import TdLog

sys.path.insert(0, str(Path(__file__).resolve().parent / "model"))
from test_eth_checked import (THRESHOLD, add_fcs, answer, bad_trailers, check_pad_edges, check_reply, displaced, far_frame,
                              rejected, split_extension, wire_bits)


def pair(dut):
    return int(dut.uio_out.value) >> ethchecked.TD_PIN & 3


async def keep_enabled(dut):
    assert int(dut.uio_oe.value) == ethchecked.TD_MASK
    await ValueChange(dut.uio_oe)
    raise AssertionError("TD output enables changed after the loader finished")


async def watch_pairs(dut, pads):
    """Keep the first and settled TD pair in each simulation time step."""
    prior = pair(dut)
    assert prior == 0
    while True:
        await ValueChange(dut.uio_out)
        first = pair(dut)
        await ReadOnly()
        for value in (first, pair(dut)):
            if value != prior:
                pads.append((int(get_sim_time("ps")), value))
                prior = value


async def watch_busy(dut, edges):
    level = 0
    while True:
        await ValueChange(dut.uo_out)
        b = (int(dut.uo_out.value) >> 2) & 1
        if b != level:
            edges.append((get_sim_time("ns"), b))
            level = b


async def exercise(dut, trials):
    assert (BUILD_ID, CLK_NS) == (sim.id_value(3, 3), 20)
    await setup(dut)
    spi = QuadSpi(dut, period=40, cs_gap=80)
    await spi.write(sim.A_HOSTCFG, [1])
    assert await spi.read(sim.A_ID) == [BUILD_ID]
    for a, data in host.coalesce(ethchecked.load_writes(THRESHOLD)):
        await spi.qxfer(0x42, a, words=data)
    await ClockCycles(dut.clk, 50)
    td, busy, want = TdLog(dut, td_pin=ethchecked.TD_PIN), [], []
    pads, high, worst = [], [], 0
    delayed = bool(os.getenv("SDF"))
    cocotb.start_soon(keep_enabled(dut))
    cocotb.start_soon(watch_pairs(dut, pads))
    cocotb.start_soon(watch_busy(dut, busy))
    for label, edges, field in trials:
        pads.clear()
        await RisingEdge(dut.clk)
        origin = int(get_sim_time("ps")) + 1_000_000
        for t, lv in edges:
            at = origin + round(t * 1000)
            await Timer(at - int(get_sim_time("ps")), unit="ps")
            spi._set(0, lv)
        end = get_sim_time("ns")
        await Timer(75, unit="us")
        if field is not None:
            want.append(field)
        assert len(td.bursts) == len(want), label
        assert [v for _, v in busy] == [1, 0] * len(want), label
        if field is None:
            assert not pads, (label, pads[:2])
            dut._log.info("%s suppressed", label)
            continue
        b = td.bursts[-1]
        check_reply(b, answer(field))
        # Both RTL and gate simulation may expose the previous TP_IDL
        # for a delta at re-enable. A real interval, even 1 ps, must fail.
        flips, skew = check_pad_edges(
            b.edges, pads, delayed, repeat=len(want) > 1)
        high.extend(flips)
        worst = max(worst, skew)
        # Sample at the falling clock to identify the launch edge. Also
        # check the gap at the actual pad, including cell and wire delay.
        gap = b.t0 - 10 - end
        actual = pads[0][0] / 1000 - end
        if not delayed:
            assert 9600 <= gap < 9620 and abs(gap - actual) < 1e-6, (label, gap)
        else:
            assert gap <= actual < gap + 10, (label, gap, actual)
        assert 9600 <= actual < 9630, (label, actual)
        dut._log.info("%s TD pad gap %.3f ns", label, actual)
        # The first TP_IDL return is also the trigger's end when a second
        # frame arrives during our wait. No early, speculative BUSY pulse.
        first_end = next(t for (prev, _), (t, v) in zip(edges, edges[1:])
                         if v == 0 and t - prev >= 200)
        accepted = busy[-2][0] - origin / 1000 - first_end
        assert 400 <= accepted < 500, (label, accepted)
        assert busy[-2][0] < b.t0 - 10 < b.t1 - 10 <= busy[-1][0], label
        dut._log.info("%s field=%d gap=%.3f ns BUSY on vs input idle=%.3f ns, off vs output idle=%.1f ns",
                      label, field, gap, accepted, busy[-1][0] - b.t1 + 10)
    # Keep the original RTL direction check. In a gate netlist the delta
    # order depends on cell ordering. Cross-check every transient against
    # the timed watcher above as well as TdLog's falling-clock assertions.
    if os.getenv("GATES") != "yes":
        td.check_flips()
    counts = {v: high.count(v) for v in set(high)}
    assert td.flips == counts, (td.flips, counts)
    dut._log.info("TD swaps through both-high %s, worst pin skew %d ps",
                  counts, worst)
    assert await spi.read(sim.A_LINESTAT) == [0]
    st, = await spi.qxfer(0x43, sim.core_reg(0, sim.C_STATUS), nread=1)
    assert st & 0x6000 == 0 and (st >> 4) & 15 == len(want)
    got = await spi.qxfer(0x4B, sim.core_reg(0, sim.C_FIFO), nread=len(want))
    assert got == want


def fault_cases():
    for name, bits in rejected():
        yield name, ethsim.line_edges(bits, 3), None
    for name, edges in bad_trailers():
        yield name, edges, None
    yield "split after a valid prefix", split_extension(), None
    early = ethsim.line_edges(wire_bits(far_frame(2048)), 1)
    end = early[-1][0]
    yield "early comparator pulse", early + [(end + 20, 1), (end + 70, 0)], None
    for delta in (13.5, -13.5, 0):
        yield f"phase step {delta} ns", displaced(delta), None if delta else 0x3025
    extended = add_fcs(far_frame(2048) + b"extra")
    yield "interior residue", ethsim.line_edges(wire_bits(extended), 3), 2048


def acceptance_cases():
    for i, field in enumerate([THRESHOLD, 2048, 65535]):
        bits = wire_bits(far_frame(field, size=64 + i, seed=i))
        e = ethsim.line_edges(bits, 3.125, 13.5, (-200, 0, 200)[i], random.Random(i),
                              (250, 300, 350)[i])
        yield "jitter", e, field
    e = ethsim.line_edges(wire_bits(far_frame(4096)), 3)
    e += ethsim.line_edges(wire_bits(far_frame(8192)), e[-1][0] - 300 + 9600)
    yield "deferred", e, 4096
    # High across the transition into the main wait, then high again at
    # the start of the retry. Neither interval is a quiet wire.
    e = ethsim.line_edges(wire_bits(far_frame(2048)), 1)
    end = e[-1][0]
    e += [(end + 420, 1), (end + 14500, 0), (end + 14520, 1), (end + 29000, 0)]
    yield "busy on entry and retry", e, 2048
    for n in (1519, 1518):
        e = ethsim.line_edges(wire_bits(far_frame(2048, size=n)), 11.625)
        yield f"{n} bytes", e, None if n == 1519 else 2048


@cocotb.test()
async def test_rejection_and_recovery(dut):
    await with_timeout(exercise(dut, fault_cases()), 4, "ms")


@cocotb.test()
async def test_verified_replies(dut):
    await with_timeout(exercise(dut, acceptance_cases()), 6, "ms")
