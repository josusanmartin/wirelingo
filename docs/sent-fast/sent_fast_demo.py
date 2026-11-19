"""Switch one core from UART to SENT and back on the frozen 8x4 design.

The sender builds SENT falling-edge intervals from nibble values. Its checksum
oracle uses polynomial long division, independent of the core's CRC tap.
"""

from pathlib import Path

import cocotb
from cocotb.triggers import ClockCycles, ValueChange
from cocotb.utils import get_sim_time

from pe import asm, host, isa, sim
from test import BUILD_ID, CLK_NS, PROFILE, UO, load_fw, setup


CORE = 2
RX = 16
PATH = Path(__file__).with_name("sent_fast_rx.pasm")
KEEP_RUNNING = 1
CLOCK_DIV = 64
HALF_PERIOD = 16 * CLOCK_DIV
UART_DIV = 52


async def watch_clock(dut, edges):
    previous = int(dut.uo_out.value) & 1
    while True:
        await ValueChange(dut.uo_out)
        current = int(dut.uo_out.value) & 1
        if current != previous:
            edges.append(int(get_sim_time(unit="ps")))
            previous = current


def crc4(data):
    value = 5
    for nibble in data:
        value = (value << 4) | nibble
    value <<= 4
    for i in range(value.bit_length() - 1, 3, -1):
        if value & (1 << i):
            value ^= 0x1D << (i - 4)
    return value


def pulses(status, data, *, corrupt_crc=False):
    return [56, 12 + status, *(12 + n for n in data), 12 + (crc4(data) ^ corrupt_crc)]


def word(status, data):
    return int("".join(f"{n:x}" for n in (status, *data)), 16)


async def drive_frames(dut, spi, frames):
    for unit, widths in frames:
        for i, width in enumerate(widths):
            # Vary rising/falling spacing while holding the low pulse at five units.
            jitter = (0, 6, -5, 3, -2)[i % 5]
            spi.set_low_inputs(0)
            await ClockCycles(dut.clk, 5 * unit)
            spi.set_low_inputs(1)
            await ClockCycles(dut.clk, (width - 5) * unit + jitter)
    spi.set_low_inputs(0)     # the falling edge that ends the last nibble
    await ClockCycles(dut.clk, 5 * unit)
    spi.set_low_inputs(1)
    await ClockCycles(dut.clk, 1000)


@cocotb.test()
async def test_sent_fast_on_frozen_rtl(dut):
    assert BUILD_ID == sim.id_value(3, 3)
    assert abs(CLK_NS - 20.834) < 1e-6
    spi = await setup(dut)
    spi.set_low_inputs(1)
    assert (await spi.read(sim.A_ID))[0] == BUILD_ID
    clock = asm.assemble("""
        .program reference_clock
        .side_set 1
        .wrap_target
            nop side 1 [15]
            nop side 0 [15]
        .wrap
    """)
    await spi.apply(host.load_program(0, clock, profile=PROFILE, side_pins=UO(0),
                                      clkdiv=CLOCK_DIV << 8))
    await spi.apply(host.start_writes(KEEP_RUNNING))
    edges = []
    monitor = cocotb.start_soon(watch_clock(dut, edges))
    await ClockCycles(dut.clk, 3 * HALF_PERIOD)

    uart = load_fw("uart_rx", RX=RX)
    sent = asm.assemble(PATH.read_text(), {"RX": RX})
    reg = lambda offset: sim.core_reg(CORE, offset)

    async def arm():
        spi.set_low_inputs(1)
        await spi.write(sim.A_FCLR, [1])
        await spi.write(sim.A_CTRL, [KEEP_RUNNING | (1 << CORE) |
                                     (1 << (CORE + 8)) | (1 << (CORE + 16))])
        await ClockCycles(dut.clk, 40)

    async def install(image, divider):
        await spi.write(sim.A_CTRL, [KEEP_RUNNING])
        await spi.apply(host.load_program(CORE, image, profile=PROFILE, in_pins=RX,
                                          clkdiv=divider << 8))

    async def uart_receive(payload):
        await arm()
        for byte in payload:
            bits = [0] + [(byte >> i) & 1 for i in range(8)] + [1]
            for bit in bits:
                spi.set_low_inputs(bit)
                await ClockCycles(dut.clk, 8 * UART_DIV)
        await expect(list(payload))

    async def expect(words, error=False):
        status = (await spi.read(reg(sim.C_STATUS)))[0]
        assert not status & (1 << 14), f"core fault {status:#x}"
        n = (status >> 4) & 15
        assert n == len(words), (n, words)
        if n:
            assert await spi.read(reg(sim.C_FIFO), n, fixed=True) == words
        assert bool((await spi.read(sim.A_FSET))[0] & 1) == error

    samples = [(0, [0, 1, 2, 3, 4, 5]), (0xB, [1, 8, 3, 15, 9, 2]), (0xF, [15, 0, 6, 7, 10, 4])]
    good = [word(status, data) for status, data in samples]

    await install(uart, UART_DIV)
    await uart_receive(b"UART")
    sent_load_start = int(get_sim_time(unit="ps"))
    await install(sent, 4)
    crcctrl, poly_hi = isa.crcctrl(0xD, 4, out_tap=1)
    assert not poly_hi
    await spi.write(reg(sim.C_CRCCTRL), [crcctrl])
    sent_load_end = int(get_sim_time(unit="ps"))

    await arm()
    # The sync measurement of the opening frame crosses the 16-bit tick wrap.
    await ClockCycles(dut.clk, 4 * 65480)
    await drive_frames(dut, spi, [(clocks, pulses(*sample)) for clocks, sample in zip((154, 192, 230), samples)])
    await expect(good)
    dut._log.info("SENT valid stream core 2: 154/192/230 clocks per unit, 3 frames, tick wrap, words %s",
                  " ".join(f"{v:07x}" for v in good))

    await arm()
    await drive_frames(dut, spi, [(192, pulses(*samples[0], corrupt_crc=True)), (192, pulses(*samples[2]))])
    await expect([good[2]], error=True)
    dut._log.info("SENT rejected bad CRC before accepting the next valid frame")

    for width, index in ((28, 0), (11, 2)):
        await arm()
        invalid_width = pulses(*samples[index])
        # Masking the out-of-range value to four bits recovers the original
        # nibble and its valid CRC. The width check has to do the rejection.
        assert (width - 12) & 15 == samples[index][1][0]
        invalid_width[2] = width
        await drive_frames(dut, spi, [(192, invalid_width), (192, pulses(*samples[1]))])
        await expect([good[1]], error=True)
        dut._log.info("SENT rejected %d-unit pulse with a CRC that would match after truncation", width)

    await arm()
    await drive_frames(dut, spi, [(192, pulses(*samples[0])[:4])])
    await ClockCycles(dut.clk, 4 * 12001)
    await expect([], error=True)
    await drive_frames(dut, spi, [(192, pulses(*samples[1]))])
    await expect([good[1]], error=True)
    dut._log.info("SENT rejected truncated frame and recovered after timeout; %d firmware words", len(sent.words))

    uart_reload_start = int(get_sim_time(unit="ps"))
    await install(uart, UART_DIV)
    uart_reload_end = int(get_sim_time(unit="ps"))
    await uart_receive(b"OK")
    await ClockCycles(dut.clk, 3 * HALF_PERIOD)
    monitor.cancel()

    half_ps = HALF_PERIOD * round(CLK_NS * 1000)
    assert edges and edges[0] < sent_load_start < uart_reload_end < edges[-1]
    assert all(b - a == half_ps for a, b in zip(edges, edges[1:])), "core 0 clock was interrupted"
    for start, end in ((sent_load_start, sent_load_end), (uart_reload_start, uart_reload_end)):
        assert any(start < edge < end for edge in edges), "clock monitor missed a reload window"
    dut._log.info("CORE RELOAD: core 2 read UART, SENT and OK on ui[0]; core 0 held %d consecutive %d-clock half-periods on uo[0]",
                  len(edges) - 1, HALF_PERIOD)
    dut._log.info("RELOAD TIMELINE PS: origin=%d sent_load=%d..%d uart_load=%d..%d last_clock_edge=%d",
                  edges[0], sent_load_start, sent_load_end, uart_reload_start, uart_reload_end, edges[-1])
