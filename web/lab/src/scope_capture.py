"""Wirelingo Signal Lab. EP1 stimuli adapted from v0.4.0 test/test.py, Apache-2.0."""

import sys, os, json, pathlib
from test import setup, rtl_control_host, PROFILE
import test
from cocotb.triggers import ClockCycles, FallingEdge
from cocotb.task import bridge
import cocotb
from pe import usb, host, asm, usbenum

sys.path.insert(0, str(pathlib.Path(test.__file__).resolve().parent / "model"))
import test_usb_enum_ep1 as ep1


@cocotb.test()
async def scope(dut):
    speed = os.environ["SPEED"]
    mode = os.environ["MODE"]
    bit = usbenum.CLOCKS_PER_BIT[speed]
    spi = await setup(dut, clock_ns=20.834)
    dut.pull_up.value = 2
    spi.set_low_inputs(0x05)
    src = asm.assemble("""
        .program report_source
            ldi r0, 0xA5
            mov pins, r0
            wait 1 pin 20
            ldi r0, 0x5A
            mov pins, r0
            halt
    """)
    prog = ep1.program(speed)
    await spi.apply(
        host.pin_owner_writes({p: 1 for p in range(24, 32)}, profile=PROFILE)
    )
    await spi.apply(host.load_program(1, src, profile=PROFILE, out_pins=(24, 8)))
    await spi.apply(usbenum.load_writes(prog, speed, start=False))
    await spi.apply(host.start_writes(3))
    await ClockCycles(dut.clk, 100)
    h = rtl_control_host(dut, bit=bit, keepalive=False)
    await bridge(lambda: ep1.configure(h, 7))()
    c = dut.user_project.u_chip
    x = c.g_core[0].g_on.u_core
    y = c.g_core[1].g_on.u_core
    u = c.u_line
    sig = [
        dut.uio_in,
        dut.uio_oe,
        dut.ext_oe,
        dut.ui_in,
        c.pin_out,
        c.flags,
        x.pc,
        x.r1,
        x.crc_eff,
        x.stalled,
        x.instr,
        x.r3,
        y.pc,
        y.halted,
        u.rcount,
        u.e_cnt,
        u.rx_on,
        u.tx_on,
        x.isr,
        x.osr,
        x.r0,
        x.r2,
        x.tbl_pend,
    ]
    rows = []
    marks = {}

    async def watch():
        while True:
            await FallingEdge(dut.clk)
            row = [int(s.value) for s in sig]
            assert row[3] & 0x80 and not (row[1] & row[2] & 3)
            assert row[10] == prog.words[row[6]] or row[-1], (row[6], row[10])
            rows.append(row)

    def mark(s):
        marks[s] = len(rows)

    w = cocotb.start_soon(watch())
    await ClockCycles(dut.clk, bit * 4)

    def poll(bad=False):
        tok = bytearray(usb.token(usb.PID_IN, 7, 1))
        if bad:
            tok[2] ^= 8
        h._send(bytes(tok))
        return h._response()

    def ack(drop=False):
        h._steps(2)
        if drop:
            h._steps(len(usb.encode(usb.handshake(usb.PID_ACK))))
        else:
            h._send(usb.handshake(usb.PID_ACK))
        h.gap(10)

    if mode == "descriptor":
        mark("read")
        assert await bridge(lambda: h.get_descriptor(7, 1, 18))() == ep1.DEV
    else:
        mark("in")
        r = await bridge(poll)(mode == "crc")
        assert r == (
            None if mode == "crc" else usb.data_packet(usb.PID_DATA0, b"\x05\xa5")
        ), r
        mark("response_end")
        if r is not None:
            await bridge(ack)(mode == "loss")
        else:
            await bridge(h.gap)(10)
        mark("change")
        spi.set_low_inputs(0x16)
        await ClockCycles(dut.clk, bit * 9 + 20)
        mark("second")
        second = await bridge(poll)()
        expected = usb.data_packet(
            usb.PID_DATA1 if mode == "ack" else usb.PID_DATA0,
            b"\x05\xa5" if mode == "loss" else b"\x16\x5a",
        )
        assert second == expected, (second, expected)
        mark("second_end")
        await bridge(ack)()
        mark("third")
        r = await bridge(poll)()
        assert r == usb.data_packet(
            usb.PID_DATA0 if mode == "ack" else usb.PID_DATA1, b"\x16\x5a"
        ), r
        await bridge(ack)()
    await ClockCycles(dut.clk, bit * 12)
    w.cancel()
    assert all(2 <= q <= 6.5 for q in h.turnarounds), h.turnarounds

    def listing(p):
        return [[hex(p.words[i]), s.split(";")[0].strip()] for i, s in p.source_lines]

    pathlib.Path(os.environ["RESULT"]).write_text(
        json.dumps(
            dict(
                bit=bit,
                marks=marks,
                prog=listing(prog),
                source=listing(src),
                labels=prog.labels,
                rows=rows,
                wire=[p.hex() if p else "" for p in h.wire],
                turns=h.turnarounds,
            )
        )
    )
