"""Write core 2's SRAM while UART TX and an I2C controller stay active."""

import json
import os
from pathlib import Path

import cocotb
from cocotb.triggers import ClockCycles, RisingEdge, ValueChange
from cocotb.utils import get_sim_time

from pe import asm, host, isa, sim
from sent_fast_demo import CORE, PATH, RX, UART_DIV, drive_frames, pulses, word
from test import BUILD_ID, CLK_NS, PROFILE, I2cEeprom, TimedSpi, UartMonitor, UO, load_fw, setup


RUNNING = 0b011
TX_DIV = 156
I2C_DIV = 60
TICK_PS = round(CLK_NS * 1000)
PAYLOAD = b"\x55" * 8  # the 8N1 pin changes at every bit boundary, including across bytes


class ReloadSpi(TimedSpi):
    """Keep CS on rising project edges and SCK on falling edges."""

    def __init__(self, dut):
        super().__init__(dut, 8 * CLK_NS, cs_setup=4.5 * CLK_NS, cs_hold=3.5 * CLK_NS, cs_gap=3.5 * CLK_NS)

    async def xfer(self, data):
        result = await super().xfer(data)
        await RisingEdge(self.dut.clk)  # Complete the four-clock CS gap.
        return result


async def watch_pin(signal, bit, transitions):
    previous = int(signal.value) >> bit & 1
    while True:
        await ValueChange(signal)
        current = int(signal.value) >> bit & 1
        if current != previous:
            transitions.append((int(get_sim_time(unit="ps")), current))
            previous = current


def uart_bits(payload):
    return [level for byte in payload for level in (0, *(byte >> i & 1 for i in range(8)), 1)]


def relative_edges(trace):
    origin = trace[0][0]
    return [(tick - origin, level) for tick, level in trace]


def check_cadence(observed, expected, limit_ps, message):
    assert observed and len(observed) == len(expected), f"{message}: unexpected edge count"
    assert all(level == want for (_, level), (_, want) in zip(observed, expected)), (
        f"{message}: unexpected edge polarity"
    )
    error = max(abs(actual - want) for (actual, _), (want, _) in zip(relative_edges(observed), expected))
    assert error <= limit_ps, f"{message}: {error} ps exceeds {limit_ps} ps"
    return error


async def read_fifo(spi, core, count):
    status = (await spi.read(sim.core_reg(core, sim.C_STATUS)))[0]
    assert not status & (3 << 13), f"core {core} halted or faulted: {status:#x}"
    assert (status >> 4) & 15 == count, f"core {core} RXF level {status:#x}, expected {count}"
    return await spi.read(sim.core_reg(core, sim.C_FIFO), count, fixed=True)


@cocotb.test()
async def test_live_reload_with_protocol_traffic(dut):
    assert BUILD_ID == sim.id_value(3, 3) and TICK_PS == 20834
    await setup(dut)
    spi = ReloadSpi(dut)
    assert (await spi.read(sim.A_ID))[0] == BUILD_ID

    sda, scl = 0, 1
    od = (1 << sda) | (1 << scl)
    dut.pull_up.value = od
    spi.set_low_inputs(1)
    await spi.apply(host.pin_owner_writes({sda: 1, scl: 1}, profile=PROFILE))
    # After reset each data bit is zero. Enabling OD before setting the
    # release levels would pull both wires low for an entire SPI write.
    assert int(dut.uio_oe.value) & od == 0 and int(dut.uio_in.value) & od == od
    setup_edges = []
    watchers = [cocotb.start_soon(watch_pin(dut.uio_oe, bit, setup_edges)) for bit in (sda, scl)]
    await spi.write(sim.A_POUT, [od | (1 << UO(0))])
    await spi.write(sim.A_POE, [0])  # UO0 is output-only; v0.4 PIN_OE is uio[7:0] (keep write for cadence)
    await spi.write(sim.A_OD, [od])
    for watcher in watchers:
        watcher.cancel()
    assert not setup_edges, f"I2C driven during setup: {setup_edges}"
    assert int(dut.uio_in.value) & od == od
    await spi.apply(host.load_program(0, load_fw("uart_tx"), profile=PROFILE,
                                      out_pins=(UO(0), 1), side_pins=UO(0), clkdiv=TX_DIV << 8))
    await spi.apply(host.load_program(1, load_fw("i2c_master", SDA=sda, SCL=scl), profile=PROFILE,
                                      out_pins=(sda, 1), in_pins=sda, clkdiv=I2C_DIV << 8))
    uart = load_fw("uart_rx", RX=RX)
    sent = asm.assemble(PATH.read_text(), {"RX": RX})
    await spi.apply(host.load_program(CORE, uart, profile=PROFILE, in_pins=RX, clkdiv=UART_DIV << 8))
    await spi.apply(host.start_writes(1 << CORE))

    async def receive_uart(payload):
        for bit in uart_bits(payload):
            spi.set_low_inputs(bit)
            await ClockCycles(dut.clk, 8 * UART_DIV)
        assert await read_fifo(spi, CORE, len(payload)) == list(payload)

    await receive_uart(b"U")
    eeprom = I2cEeprom(dut, sda, scl)
    eeprom.mem[0x10:0x16] = bytes.fromhex("de ad be ef 12 34")
    i2c_edges = []
    scl_watch = cocotb.start_soon(watch_pin(dut.uio_in, scl, i2c_edges))

    async def queue_i2c(address):
        # START, write address and pointer, repeated START, read address,
        # two bytes with ACK/NACK, STOP. The eight words fit in the TX FIFO.
        commands = [2, 0xA0 << 24, address << 24, 2, 0xA1 << 24, 1, 5, 3]
        await spi.write(sim.core_reg(1, sim.C_FIFO), commands, fixed=True)

    async def check_i2c(edge_cursor, log_cursor, address, reply):
        assert eeprom.log[log_cursor:] == [
            "S", "Aa0", f"W{address:02x}", "S", "Aa1",
            *(f"R{byte:02x}" for byte in reply), "P",
        ], f"I2C transaction at {address:02x}: {eeprom.log[log_cursor:]}"
        assert await read_fifo(spi, 1, 5) == [0, 0, 0, *reply]
        assert (await spi.read(sim.A_FSET))[0] & 2 == 0, "I2C bus fault"
        edges = i2c_edges[edge_cursor:]
        assert edges, "I2C transaction has no SCL transitions"
        return edges

    # Uninterrupted control transaction on the same traces, same program
    # and same digital peer. Only the register pointer and read data vary.
    await queue_i2c(0x10)
    await spi.apply(host.start_writes(1 << 1, enabled_before=1 << CORE))
    await ClockCycles(dut.clk, 40_000)
    reference = await check_i2c(0, 0, 0x10, [0xDE, 0xAD])

    uart_edges = []
    tx_watch = cocotb.start_soon(watch_pin(dut.uo_out, 0, uart_edges))
    uart_peer = UartMonitor(dut, lambda: int(dut.uo_out.value) & 1, 8 * TX_DIV)
    await spi.write(sim.core_reg(0, sim.C_FIFO), list(PAYLOAD), fixed=True)
    await spi.apply(host.start_writes(1, enabled_before=0b110))

    async def reload(image, divider, target):
        await spi.write(sim.A_CTRL, [RUNNING])
        writes = host.load_program(CORE, image, profile=PROFILE, in_pins=RX, clkdiv=divider << 8)
        # Separate the instruction burst from configuration and enable writes.
        load_start = int(get_sim_time(unit="ps"))
        await spi.apply(writes[:len(image.words)])
        load_end = int(get_sim_time(unit="ps"))
        await spi.apply(writes[len(image.words):])
        if target == "SENT":
            ctrl, hi = isa.crcctrl(0xD, 4, out_tap=1)
            assert not hi
            await spi.write(sim.core_reg(CORE, sim.C_CRCCTRL), [ctrl])
        await spi.write(sim.A_FCLR, [1])
        restart_and_clear = (1 << (CORE + 8)) | (1 << (CORE + 16))
        await spi.write(sim.A_CTRL, [RUNNING | (1 << CORE) | restart_and_clear])
        await ClockCycles(dut.clk, 40)
        return dict(target=target, words=len(image.words), start_ps=load_start, end_ps=load_end)

    edge_cursor, log_cursor = len(i2c_edges), len(eeprom.log)
    await queue_i2c(0x12)
    await ClockCycles(dut.clk, 2048)
    sent_load = await reload(sent, 4, "SENT")
    sample = (0xB, [1, 8, 3, 15, 9, 2])
    await drive_frames(dut, spi, [(154, pulses(*sample))])
    sent_result = word(*sample)
    assert await read_fifo(spi, CORE, 1) == [sent_result]
    assert (await spi.read(sim.A_FSET))[0] & 1 == 0, "SENT receiver flagged an error"
    during_sent_load = await check_i2c(edge_cursor, log_cursor, 0x12, [0xBE, 0xEF])

    edge_cursor, log_cursor = len(i2c_edges), len(eeprom.log)
    await queue_i2c(0x14)
    await ClockCycles(dut.clk, 2048)
    uart_load = await reload(uart, UART_DIV, "UART")
    await receive_uart(b"R")
    assert (await spi.read(sim.A_FSET))[0] & 1 == 0, "UART receiver flagged an error"
    await ClockCycles(dut.clk, 42_000)
    during_uart_load = await check_i2c(edge_cursor, log_cursor, 0x14, [0x12, 0x34])
    scl_watch.cancel()
    tx_watch.cancel()

    bits = uart_bits(PAYLOAD)
    expected_uart = [(i * 8 * TX_DIV * TICK_PS, level)
                     for i, (prior, level) in enumerate(zip([1, *bits], bits)) if prior != level]
    # Delayed cells can move pin events within a clock. An allowed difference
    # must remain smaller than the distance to the next project cycle.
    delayed = os.environ.get("WIRELINGO_DEMO_DELAYED") == "1"
    limit_ps = (TICK_PS - 1) // 2 if delayed else 0
    uart_error = check_cadence(uart_edges, expected_uart, limit_ps, "UART TX edge cadence changed")
    assert bytes(uart_peer.rx) == PAYLOAD and uart_peer.errors == 0
    scl_errors = []
    for load, trace in ((sent_load, during_sent_load), (uart_load, during_uart_load)):
        scl_errors.append(check_cadence(trace, relative_edges(reference), limit_ps,
                                       f"I2C cadence changed during {load['target']} load"))
        start, end = load["start_ps"], load["end_ps"]
        assert trace[0][0] < start < end < trace[-1][0], "SRAM burst is outside the I2C transaction"
        assert uart_edges[0][0] < start < end < uart_edges[-1][0], "SRAM burst is outside the UART stream"
        load["scl_edges"] = sum(start < tick < end for tick, _ in trace)
        load["uart_edges"] = sum(start < tick < end for tick, _ in uart_edges)
        assert load["scl_edges"] >= 8 and load["uart_edges"] >= 2, load

    record = dict(clock_ps=TICK_PS, uart_bit_clocks=8 * TX_DIV, uart_bytes=PAYLOAD.hex(),
                  uart=uart_edges, scl_reference=reference,
                  scl=[during_sent_load, during_uart_load], i2c=["beef", "1234"],
                  core2=["U", f"{sent_result:07x}", "R"], loads=[sent_load, uart_load],
                  timing=dict(limit_ps=limit_ps, uart_error_ps=uart_error, scl_error_ps=scl_errors))
    Path("reload_trace.json").write_text(json.dumps(record, separators=(",", ":")) + "\n")
    dut._log.info("Core 0 UART %s with %d cycle-matched pin transitions",
                  PAYLOAD.hex(" "), len(uart_edges))
    dut._log.info("Core 1 I2C BE EF then 12 34; each set of %d SCL edges matched the control transaction",
                  len(reference))
    dut._log.info("Pin cadence error in ps: UART %d, SCL %d and %d, limit %d",
                  uart_error, *scl_errors, limit_ps)
    for load in record["loads"]:
        dut._log.info("%s bank write: %d words, %.3f us, %d UART and %d SCL edges strictly inside",
                      load["target"], load["words"], (load["end_ps"] - load["start_ps"]) / 1e6,
                      load["uart_edges"], load["scl_edges"])
    dut._log.info("Core 2 received U, %07x and R on ui[0]", sent_result)
