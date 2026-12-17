"""Two receive paths, identical Ethernet bytes. Run with test/Makefile at 50 MHz."""

import json
import os
from pathlib import Path

import cocotb
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge, Timer
from cocotb.utils import get_sim_time

from pe import host, rmii, sim, ethchecked, ethsim
import test as base
import test_rmii_rtl as rm
from test_eth_checked_rtl import TdLog, check_reply, answer, far_frame, THRESHOLD

CASES = [
    ("match", 2000, 0x88B5),
    ("low", 999, 0x88B5),
    ("fcs", 2000, 0x88B5),
    ("type", 2000, 0x88B4),
]


def request(name, field, kind):
    raw = bytearray(far_frame(field, ethertype=kind))
    raw[-1] ^= int(name == "fcs")
    assert rmii.fcs_ok(raw) == (name != "fcs")
    return bytes(raw)


def registers(dut):
    x = dut.user_project.u_chip.g_core[0].g_on.u_core
    assert int(dut.ui_in.value) & 128
    return [
        int(signal.value)
        for signal in (x.pc, x.r1, x.r2, x.isr, x.crc_eff, x.instr, x.tbl_pend)
    ]


def save(name, rows, raw, **meta):
    path = Path(os.environ["CAPTURES"]) / (name + ".json")
    path.write_text(
        json.dumps(dict(rows=rows, raw=raw.hex(), **meta), separators=(",", ":"))
    )


@cocotb.test()
async def fast(dut):
    assert base.CLK_NS == 20
    slow, spi = await rm.setup(dut)
    await rm.load(
        spi,
        host.load_program(0, rmii.firmware("rmii_match.pasm"), profile=base.PROFILE),
    )
    await slow.write(rm.FIFO0, [THRESHOLD])
    await slow.write(sim.A_CTRL, [1 | (1 << 8)])
    for name, field, kind in CASES:
        raw = request(name, field, kind)
        phy = rmii.PhyRx()
        phy.idle(40)
        phy.frame(raw)
        phy.idle(rmii.MIN_GAP)
        rows = []
        await FallingEdge(dut.clk)
        for rxd, crs in phy.pins:
            dut.ext_val.value = rmii.rx_pads(rxd, crs)
            await FallingEdge(dut.clk)
            # Sample the launched inputs and settled outputs of the same rising edge.
            val = int(dut.uio_in.value)
            assert val & 19 == (rxd | (crs << 4))
            rows.append(
                [
                    val & 3,
                    (val >> 4) & 1,
                    (int(dut.uo_out.value) >> 3) & 1,
                    *registers(dut),
                ]
            )
        rises = [i for i in range(1, len(rows)) if rows[i][2] and not rows[i - 1][2]]
        assert rises == ([149] if name in ("match", "fcs") else []), rises
        assert rmii.from_dibits([s[0] for s in rows[44:332]]) == rmii.PREAMBLE + raw
        save("rmii-" + name, rows, raw, hit=rises)
    assert await spi.qxfer(0x4B, rm.FIFO0, nread=2) == [2000, 2000]


@cocotb.test()
async def checked(dut):
    assert base.CLK_NS == 20
    await base.setup(dut)
    spi = base.QuadSpi(dut, period=40, cs_gap=80)
    await spi.write(sim.A_HOSTCFG, [1])
    for a, data in host.coalesce(ethchecked.load_writes(THRESHOLD)):
        await spi.qxfer(0x42, a, words=data)
    await ClockCycles(dut.clk, 50)
    td = TdLog(dut, td_pin=ethchecked.TD_PIN)
    for name, field, kind in CASES:
        raw = request(name, field, kind)
        rows = []

        async def watch():
            while True:
                await FallingEdge(dut.clk)
                assert int(dut.uio_oe.value) == ethchecked.TD_MASK
                rows.append(
                    [
                        int(dut.ui_in.value) & 1,
                        (int(dut.uo_out.value) >> 2) & 1,
                        (int(dut.uio_out.value) >> 5) & 3,
                        *registers(dut),
                    ]
                )

        await RisingEdge(dut.clk)
        w = cocotb.start_soon(watch())
        t0 = int(get_sim_time("ps"))
        for t, v in ethsim.line_edges(ethsim.wire_bits(raw), 1003):
            await Timer(t0 + round(t * 1000) - int(get_sim_time("ps")), unit="ps")
            spi._set(0, v)
        await Timer(75, unit="us")
        w.cancel()
        assert len(td.bursts) == 1
        active = [i for i, r in enumerate(rows) if r[1]]
        tx = [i for i, r in enumerate(rows) if r[2]]
        reply = ""
        if name == "match":
            b = td.bursts[0]
            check_reply(b, answer(field))
            assert active and tx and active[0] < tx[0] and active[-1] >= tx[-1]
            gap = (b.t0 - 10) - t0 / 1000 - t
            assert 9600 <= gap < 9620
            reply = answer(field).hex()
        else:
            assert not active and not tx
        save(
            "checked-" + name,
            rows,
            raw,
            reply=reply,
            rx_start=50,
            rx_end=2930,
            busy=active[:1],
            tx=tx[:1],
            end_ns=t,
            dt_ns=gap if reply else None,
        )
    assert await spi.qxfer(0x4B, rm.FIFO0, nread=1) == [2000]
