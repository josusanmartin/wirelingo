"""Sweep the receive phase at the pins with the real Ethernet quiet paths.

The separate test_eth_checked_rtl runs complete unmodified frames. This
test replaces their prefix with a trigger and loops after the first OUT
so both timing paths can see the same fractional-clock stimulus.
"""

import os

import cocotb
from cocotb.triggers import ClockCycles, RisingEdge, Timer, ValueChange, with_timeout
from cocotb.utils import get_sim_time

from pe import asm, ethchecked, host, sim
from test import BUILD_ID, CLK_NS, QuadSpi, setup

CLK = 20_000  # ps
PHASES = (0, 1, *range(50, 2501, 50), 2700, 3000, 3500, 4000, 5000, 7000, 10000,
          12500, 15000, 17500, 19500, 19999)


def fixture(entry):
    p = ethchecked.program(1000)
    # Check the counter values against the loaded image as well as the
    # immediate locations. Preserve the real WAIT through first OUT.
    guard = asm.assemble("ldi r0, 17").words[0]
    timeout = asm.assemble("ldi r1, 8").words[0]
    assert p.words[p.labels["next_byte"] - 1] == guard
    assert p.words[p.labels["defer"] - 4] == timeout
    prelude = asm.assemble(f"""
        pin 10, lo
        ldi r1, 0x5555
        mov osr, r1
        ldi r0, 17
        wait 1 pin 16
        ldi r1, 8
        jmp {p.labels[entry]}
    """).words
    changes = dict(enumerate(prelude))
    changes[p.labels["first"] + 1] = asm.assemble("jmp 0").words[0]
    writes = [(a, changes.get(a, value)) for a, value in ethchecked.load_writes(1000)]
    image = dict(writes)
    for i in range(p.labels["defer"], p.labels["first"] + 1):
        assert image[i] == p.words[i]
    return writes


async def first_edge(dut):
    while int(dut.uio_out.value) & ethchecked.TD_MASK == 0:
        await ValueChange(dut.uio_out)
    return int(get_sim_time("ps"))


@cocotb.test(timeout_time=3, timeout_unit="ms")
@cocotb.parametrize(entry=["defer", "resume"])
async def test_quiet_paths(dut, entry):
    assert (BUILD_ID, CLK_NS) == (sim.id_value(3, 3), 20)
    await setup(dut)
    spi = QuadSpi(dut, period=40, cs_gap=80)
    await spi.write(sim.A_HOSTCFG, [1])
    assert await spi.read(sim.A_ID) == [BUILD_ID]
    for addr, words in host.coalesce(fixture(entry)):
        await spi.qxfer(0x42, addr, words=words)
    await ClockCycles(dut.clk, 50)
    gaps = []
    for phase in PHASES:
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        assert int(dut.uio_oe.value) == ethchecked.TD_MASK
        assert int(dut.uio_out.value) & ethchecked.TD_MASK == 0
        spi._set(0, 1)
        await RisingEdge(dut.clk)
        await Timer(8 * CLK + phase, unit="ps")
        spi._set(0, 0)
        start = int(get_sim_time("ps"))
        gap = await with_timeout(first_edge(dut), 12, "us") - start
        gaps.append((gap, phase))
        if not os.getenv("SDF"):
            assert gap == 480 * CLK + (-phase % CLK), (entry, phase, gap)
        assert 9_600_000 <= gap < 9_630_000, (entry, phase, gap)
        await Timer(3, unit="us")
    dut._log.info("%s %d phases, (gap, phase) ps min %r max %r",
                  entry, len(gaps), min(gaps), max(gaps))
