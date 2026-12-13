"""Learn an I2C register snapshot and replay it from one bank with SPI idle."""

import json
from pathlib import Path
import random
import sys
from types import SimpleNamespace

import cocotb
from cocotb.task import bridge, resume
from cocotb.triggers import ClockCycles, ReadOnly, Timer, ValueChange
from cocotb.utils import get_sim_time

from pe import asm, host, i2cbus, la, sim
from test import BUILD_ID, CLK_NS, PROFILE, BusEeprom, OdBus, TimedSpi, i2c_session, load_fw, setup

from image import BUS, SDA, SCL, assembly, micropython_module, observed_registers
from recovery import interrupted_read

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "baseline-protocols"))
from i2c_controller import MINIMUM_PS, pin_timings

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools" / "micropython"))
from protoemu import ProtoEmu


class FastMaster(i2cbus.Master):
    """Clock the unchanged transaction logic at 1.4 µs low and 1.1 µs high."""

    def _scl_release(self):
        self._line(self.scl, 1)
        yield 16  # allow the fixture's 4 ns external-drive delay to settle
        assert self.bus() & (1 << self.scl), "SCL did not go high on schedule"

    def _start(self):
        self._line(self.sda, 1)
        # A repeated START follows a falling SCL edge after the pointer ACK.
        yield 1400
        yield from self._scl_release()
        yield 700
        self._line(self.sda, 0)
        yield 700
        self._line(self.scl, 0)

    def _bit(self, level):
        yield 600
        self._line(self.sda, level)
        yield 800
        yield from self._scl_release()
        yield 534
        bit = self._sda_in()
        yield 550
        self._line(self.scl, 0)
        return bit


async def assert_idle_spi(dut):
    while True:
        assert int(dut.ui_in.value) & 0xC0 == 0x80, "SPI active during autonomous replay"
        await ValueChange(dut.ui_in)


async def capture_replay(dut, edges):
    while True:
        await ValueChange(dut.uio_in)
        await ReadOnly()
        state = int(dut.uio_in.value) & BUS
        if state != edges[-1][1]:
            edges.append((int(get_sim_time(unit="ps")), state))


async def assert_scl_released(dut):
    while True:
        assert int(dut.uio_oe.value) & (1 << SCL) == 0, "the replay target drove SCL"
        await ValueChange(dut.uio_oe)


def longest_data_delay(edges):
    previous = BUS
    fell = changed = None
    delays = []
    for time, state in edges:
        if previous & 2 and not state & 2:
            fell = time
            changed = time
        if not previous & 2 and not state & 2 and (previous ^ state) & 1:
            changed = time
        if not previous & 2 and state & 2:
            delays.append(changed - fell)
        previous = state
    return max(delays)


@bridge
def load_with_board_driver(spi, target):
    # Use the driver's own register serialization. Only the GPIO-level SPI
    # transfer runs on cocotb's clock rather than the demo board's pins.
    pe = ProtoEmu(SimpleNamespace(ui_in=SimpleNamespace(value=0)))

    @resume
    async def xfer(data, nread=0):
        return await spi.xfer(bytes(data) + bytes(nread))

    pe.xfer = xfer
    generated = {}
    exec(micropython_module(target), generated)
    generated["load_snapshot"](pe)
    assert pe.read(sim.A_CTRL) & 7 == 2


@cocotb.test(timeout_time=6, timeout_unit="ms")
async def test_i2c_autonomous_snapshot(dut):
    assert (BUILD_ID, CLK_NS) == (0x50453304, 20.834)
    await setup(dut)
    await ClockCycles(dut.clk, 4)
    await Timer(4, unit="ns")
    spi = TimedSpi(dut, period=2 * CLK_NS, cs_setup=CLK_NS, cs_hold=CLK_NS, cs_gap=4 * CLK_NS)
    assert await spi.read(sim.A_ID) == [BUILD_ID]
    dut.pull_up.value = BUS
    await spi.write(sim.A_POUT, [BUS])
    await spi.write(sim.A_OD, [BUS])
    await spi.apply(host.pin_owner_writes({SDA: 1, SCL: 1}, profile=PROFILE))
    capture = load_fw("la_capture", MASK=BUS)
    await spi.apply(host.load_program(0, capture, profile=PROFILE, in_pins=SDA))

    bus = OdBus([SDA, SCL])
    address = 0x52
    eeprom = BusEeprom(dut, bus, SDA, SCL, addr=address)
    rng = random.Random(23)
    original = bytes(rng.getrandbits(8) for _ in range(256))
    eeprom.mem[:] = original
    probes = [("wr", address, [0x12], 6), ("wr", address, [0xFC], 6)]
    master, words = await i2c_session(dut, spi, bus, probes)
    eeprom.remove()
    ranges = [range(0x12, 0x18), (*range(0xFC, 0x100), 0, 1)]
    assert master.results == [[original[index] for index in span] for span in ranges]
    learned_address, learned = observed_registers(words)
    assert learned_address == address and learned == {index: original[index] for span in ranges for index in span}

    target = asm.assemble(assembly(learned_address, learned))
    assert len(target.data) == 64
    await load_with_board_driver(spi, target)
    assert int(dut.uio_in.value) & BUS == BUS
    origin = int(get_sim_time(unit="ps"))
    edges = [(origin, BUS)]
    watches = [cocotb.start_soon(fn) for fn in
               (assert_idle_spi(dut), capture_replay(dut, edges), assert_scl_released(dut))]

    replay = FastMaster(lambda: int(dut.uio_in.value), SDA, SCL, half=1400)
    operations = [("r", address, 1), *probes, ("wr", address, [0xA0], 2),
                  ("w", address, [0x12, 0xA5, 0x5C]), ("r", address, 1), ("r", address, 1),
                  ("r", address + 1, 1), ("wr", address, [0], 2)]
    for ns in replay.run(operations):
        bus.set("master", replay.low)
        await Timer(ns, unit="ns")
    bus.set("master", 0)
    await Timer(2, unit="us")
    for watch in watches:
        watch.cancel()

    want = [[original[0]], *master.results, [0xFF, 0xFF], [True, True, False, False],
            [original[0x12]], [original[0x13]], None, list(original[:2])]
    assert replay.results == want, (replay.results, want)
    assert int(dut.uio_oe.value) & BUS == 0 and int(dut.uio_in.value) & BUS == BUS
    status = (await spi.read(sim.core_reg(1, sim.C_STATUS)))[0]
    assert status & 0x60FF == 0

    relative = [(t - origin, levels) for t, levels in edges]
    transfers = la.i2c_transactions(la.i2c_events(la.Capture(edges=relative), SDA, SCL))
    assert len(transfers) == 13
    assert any((t["rw"], t["data"], t["acks"]) == ("W", [0x12, 0xA5, 0x5C], [True, False, False])
               for t in transfers)
    assert [t["addr"] for t in transfers if not t["addr_ack"]] == [address + 1]
    minima = {name: min(samples) for name, samples in pin_timings(relative).items()}
    for name, limit in MINIMUM_PS[400].items():
        assert minima[name] >= limit, (name, minima[name], limit)
    maximum_delay = longest_data_delay(relative)
    assert maximum_delay <= 900_000, maximum_delay
    assert minima["period"] == 2_500_000

    # These legal register bytes look like a jump outside bank 1 if the
    # loader treats a packed table word as an instruction.
    packed_bytes = [0, 0, 3, 0xFF]
    extra = dict(zip(range(0x20, 0x24), packed_bytes))
    target_with_extra = asm.assemble(assembly(address, learned | extra))
    await load_with_board_driver(spi, target_with_extra)
    replay_extra = FastMaster(lambda: int(dut.uio_in.value), SDA, SCL, half=1400)
    for ns in replay_extra.run([("wr", address, [0x20], len(packed_bytes))]):
        bus.set("master", replay_extra.low)
        await Timer(ns, unit="ns")
    assert replay_extra.results == [packed_bytes], replay_extra.results

    Path("i2c_snapshot_capture.hex").write_text("".join(f"{word:08x}\n" for word in words))
    Path("i2c_snapshot.json").write_text(json.dumps(
        {"clock_ns": CLK_NS, "address": address, "observed_registers": learned, "capture_records": len(words),
         "program_words": len(target.words) - len(target.data), "table_words": len(target.data),
         "minimum_timing_ps": minima, "max_sda_change_after_scl_fall_ps": maximum_delay,
         "replay_results": replay.results, "replay_transfers": transfers}, indent=2) + "\n")
    dut._log.info("I2C snapshot: %d captured registers at %02x, %d code + %d table words, %d fast-mode trials",
                  len(learned), address, len(target.words) - len(target.data), len(target.data), len(operations))

def check_recovery_edges(edges, address, value, field, prefix, ending):
    events = la.i2c_events(la.Capture(edges=edges), SDA, SCL)
    boundaries = [(event[0], event[1]) for event in events if event[0] in ("S", "P")]
    expected = ["S", "P", "S"] + (["P"] if ending == "STOP" else []) + ["S", "P"]
    assert [kind for kind, _ in boundaries] == expected, boundaries
    start, end = boundaries[2][1], boundaries[3][1]
    # The controller releases SCL once more to signal STOP or repeated START.
    clocks = sum(1 for (_, before), (t, after) in zip(edges, edges[1:])
                 if start < t < end and not (before & (1 << SCL)) and after & (1 << SCL))
    assert clocks == prefix + 1 + (9 if field == "pointer" else 0), (clocks, prefix)
    read_start = boundaries[-2][1]
    read = [(event[2], event[3]) for event in events if event[0] == "B" and event[1] > read_start]
    assert read == [(address << 1 | 1, True), (value, False)], read
    return clocks


@cocotb.test(timeout_time=6, timeout_unit="ms")
async def test_i2c_autonomous_recovery(dut):
    spi = await setup(dut)
    dut.pull_up.value = BUS
    archive = Path(__file__).with_name("capture.hex")
    address, registers = observed_registers(int(word, 16) for word in archive.read_text().split())
    pointer, value = 0x12, 0x71
    assert address == 0x52 and registers[pointer] == value
    assert list(registers.values()).count(value) == 1
    program = asm.assemble(assembly(address, registers))
    await spi.write(sim.A_POUT, [BUS])
    await spi.write(sim.A_OD, [BUS])
    await spi.apply(host.pin_owner_writes({SDA: 1, SCL: 1}, profile=PROFILE))
    await spi.apply(host.load_program(1, program, profile=PROFILE, out_pins=(SDA, 1), in_pins=SDA))
    await spi.apply(host.start_writes(2))
    await ClockCycles(dut.clk, 30)
    bus = OdBus([SDA, SCL])
    master = FastMaster(lambda: int(dut.uio_in.value), SDA, SCL, half=1400)
    assert int(dut.uio_in.value) & BUS == BUS
    edges = [(int(get_sim_time(unit="ps")), BUS)]
    watches = [cocotb.start_soon(fn) for fn in
               (assert_idle_spi(dut), capture_replay(dut, edges), assert_scl_released(dut))]
    results = []
    try:
        for field in ("address", "pointer"):
            for ending in ("repeated START", "STOP"):
                for bits in range(1, 8):
                    first = len(edges) - 1
                    transaction = interrupted_read(master, address, pointer, field, bits, ending)
                    while True:
                        try:
                            delay = next(transaction)
                        except StopIteration as done:
                            assert done.value == [value], (field, ending, bits, done.value)
                            done_value = done.value[0]
                            break
                        bus.set("master", master.low)
                        await Timer(delay, unit="ns")
                    clocks = check_recovery_edges(edges[first:], address, value, field, bits, ending)
                    results.append({"field": field, "ending": ending, "prefix_bits": bits,
                                    "observed_clocks_before_boundary": clocks, "read_byte": done_value})
    finally:
        for watch in watches:
            watch.cancel()
    assert int(dut.uio_oe.value) & BUS == 0 and int(dut.uio_in.value) & BUS == BUS
    status, = await spi.read(sim.core_reg(1, sim.C_STATUS))
    assert status & 0x60FF == 0
    Path("i2c_recovery.json").write_text(json.dumps(results, indent=2) + "\n")
