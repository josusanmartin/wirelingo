"""Run with make -C test COCOTB_TEST_MODULES=test_three_buses.

One serial host port, three simultaneous protocols. See docs/three-buses.md
for the service budget and why one negative control expects a flipped bit.
"""
from bisect import bisect_right
from collections import Counter
import json
import os
from pathlib import Path

import cocotb
from cocotb.triggers import ReadOnly, Timer, ValueChange
from cocotb.utils import get_sim_time

from pe import asm, host, i2c_controller, sim, spipacked
from test import BusEeprom, CLK_NS, FW, OdBus, PROFILE, TimedSpi, load_fw, load_python_file, setup
import test_i2c_preset_pins as i2c


CLK = round(CLK_NS * 1000)         # ps
PHASE = 8000                      # host edges after project clock rises, ps
EPOCH = 3840
FIFO = [sim.core_reg(c, sim.C_FIFO) for c in range(3)]
STATUS = [sim.core_reg(c, sim.C_STATUS) for c in range(3)]
TIMING = load_python_file(FW.parent / "docs/baseline-protocols/i2c_controller.py")
UART = bytes(i & 255 for i in range(384))
TX = bytes((i * 71 + 9) & 255 for i in range(256))
RX = bytes((i * 91 + 54) & 255 for i in range(256))
DATA = bytes((i + 0xF8) & 255 for i in range(16))
COMMANDS = [2, 0xA4 << 24, 0xF8 << 24, 2, 0xA5 << 24] + [1] * 15 + [5, 3]


def now():
    return int(get_sim_time(unit="ps"))


async def peripheral(dut, spi):
    """Mode 3. Launch MISO two clocks after each physical falling edge."""
    previous = 2
    n = 0
    while True:
        await ValueChange(dut.uo_out)
        pins = int(dut.uo_out.value)
        if previous and not pins & 2:
            assert not pins & 4 and n < 2048
            bit = RX[n // 8] >> (7 - n % 8) & 1
            n += 1
            await Timer(2 * CLK, unit="ps")
            spi.set_low_inputs((spi.ui & 2) | bit)
        previous = pins & 2


async def uart(spi, data=UART):
    await Timer(40 * CLK + 3000, unit="ps")
    for i, value in enumerate(data):
        for bit in [0] + [(value >> n) & 1 for n in range(8)] + [1]:
            spi.set_low_inputs((spi.ui & 1) | (bit << 1))
            await Timer(8 * CLK, unit="ps")
        if i == 35:                # one extra idle bit after byte 36
            await Timer(8 * CLK, unit="ps")


async def capture(signal, mask, edges):
    prev = int(signal.value) & mask
    edges.append((now(), prev))
    while True:
        await ValueChange(signal)
        await ReadOnly()
        cur = int(signal.value) & mask
        if cur != prev:
            edges.append((now(), cur))
            prev = cur


async def configure(spi, program):
    await spi.write(sim.A_POUT, [i2c.BUS | (1 << 9) | (1 << 10)])
    await spi.write(sim.A_OD, [i2c.BUS])
    await spi.apply(host.pin_owner_writes({3: 1, 2: 1}, profile=PROFILE))
    source = (FW / "spi_master_packed.pasm").read_text()
    spi_fw = asm.assemble_all(source, dict(CS=10, CPOL=1, WORD_BITS=32))[1]
    await spi.apply(host.load_program(0, spi_fw, profile=PROFILE, out_pins=(8, 1),
                                      side_pins=9, in_pins=16, clkdiv=3 << 8))
    i2c_fw = i2c_controller.assemble(400, sda=i2c.SDA, scl=i2c.SCL)
    project = 48_000_000 if CLK == 20_834 else 50_000_000
    freq = i2c_controller.tick_hz(400)
    await spi.apply(host.load_program(1, i2c_fw, profile=PROFILE,
                                      clkdiv=host.clkdiv_for(project, freq)))
    await spi.apply(host.load_program(2, program, profile=PROFILE, in_pins=17, clkdiv=1 << 8))
    await spi.write(FIFO[0], spipacked.encode(TX)[:8], fixed=True)
    await spi.write(FIFO[1], COMMANDS[:8], fixed=True)


async def service(spi, first):
    rx = [[], [], []]
    tx = [spipacked.encode(TX)[8:], COMMANDS[8:]]
    start = now()

    async def at(epoch, offset):
        remaining = start + (epoch * EPOCH + offset) * CLK - now()
        assert remaining >= 53 * CLK, (epoch, offset, remaining)
        await Timer(remaining, unit="ps")

    async def read(core, n=4):
        rx[core].extend(await spi.read(FIFO[core], n, fixed=True))

    async def write(core, n=4):
        words = tx[core][:n]
        del tx[core][:n]
        if words:
            await spi.write(FIFO[core], words, fixed=True)

    async def status(core):
        st, = await spi.read(STATUS[core])
        assert not st & 0x6000, hex(st)
        return st

    async def i2c_service():
        st = await status(1)
        n = min(4, st >> 4 & 15)
        if n:
            await read(1, n)
        await write(1, min(4, 8 - (st & 15)))

    # Eight epochs of 48 UART and 32 full-duplex SPI bytes each, then
    # drain. Status-based I2C service is bounded to four words each way.
    for epoch in range(9):
        if epoch:
            await at(epoch, 140)
            await read(2)
            await at(epoch, 520)
            await read(0)
            if epoch == 8:
                await at(epoch, 1000)
                st = await status(2)
                n = st >> 4 & 15
                assert n in (3, 4)
                await read(2, n)
                await at(epoch, 2000)
                await i2c_service()
                break
            await at(epoch, 900)
            await write(0)
            await at(epoch, 1280)
            await read(2)
        await at(epoch, 1720)
        await write(0)
        await at(epoch, 2090)
        await read(0)
        await at(epoch, 2560 if epoch else first)
        await read(2)
        await at(epoch, 3020 if epoch else 3160)
        await i2c_service()
    assert tx == [[], []], tx
    assert now() - start == 32_854 * CLK
    return rx


def transitions(edges, mask):
    prev = edges[0][1] & mask
    for t, pins in edges[1:]:
        level = pins & mask
        if level != prev:
            yield t, level
            prev = level


def check_host(trace, origin, end, first, drop, rx):
    """Decode the actual host command, address and length from ui[7:5]."""
    ui = trace["ui_in"]
    all_miso = [t for t, _ in transitions(trace["uo_out"], 128)]
    assert not trace["uo_out"][0][1] & 128 and bisect_right(all_miso, origin) % 2 == 0
    miso = [t for t in all_miso if origin <= t < end]
    fifo_reads = {address: [] for address in FIFO}
    fifo_writes = {address: [] for address in FIFO[:2]}
    counts = Counter()
    frames = []
    samples = []
    active = False
    total = 0
    prev = 0x80
    uart_reads = []
    for t, pins in ui:
        if not origin <= t < end:
            continue
        if prev & 128 and not pins & 128:
            assert not active and not pins & 64
            begin, active, bits = t, True, 0
            sent = received = 0
        if pins & 64 and not prev & 64:
            assert active and t - begin == 2 * (bits + 1) * CLK
            samples.append(t)
            sent = (sent << 1) | (pins >> 5 & 1)
            received = (received << 1) | (bisect_right(miso, t) & 1)
            bits += 1
        if prev & 64 and not pins & 64:
            assert active and t - begin == (2 * bits + 1) * CLK
        if pins & 128 and not prev & 128:
            assert active and t - begin == (2 * bits + 2) * CLK
            tx = sent.to_bytes(bits // 8, "big")
            ack = received.to_bytes(bits // 8, "big")
            cmd, address = tx[0], int.from_bytes(tx[1:3], "big")
            words, remainder = divmod(bits - 24 - 8 * (cmd & 1), 32)
            assert 1 <= words <= 4 and not remainder
            if cmd & 1:
                assert not any(tx[3:]) and not any(ack[:4])
                if address in fifo_reads:
                    fifo_reads[address].extend(int.from_bytes(ack[i:i + 4], "big")
                                               for i in range(4, len(ack), 4))
            else:
                assert not any(ack)
                fifo_writes[address].extend(int.from_bytes(tx[i:i + 4], "big")
                                            for i in range(3, len(tx), 4))
            counts[cmd, address] += words
            if address == FIFO[2]:
                uart_reads.append(begin)
            if frames:
                assert begin - origin - frames[-1][1] >= 4 * CLK
            frames.append([begin - origin, t - origin, cmd, address, words, bits, tx.hex(), ack.hex()])
            total += bits
            active = False
        prev = pins
    assert not active and uart_reads[0] == origin + first * CLK
    assert counts == {(10, FIFO[0]): 57, (10, FIFO[1]): 14,
                      (11, FIFO[0]): 64, (11, FIFO[1]): 19, (11, FIFO[2]): 96 - drop,
                      (3, STATUS[1]): 9, (3, STATUS[2]): 1}
    assert len(frames) == 78 and total == 10_656 - 32 * drop
    assert [fifo_reads[a] for a in FIFO] == rx
    assert fifo_writes[FIFO[0]] == spipacked.encode(TX)[8:]
    assert fifo_writes[FIFO[1]] == COMMANDS[8:]
    mosi = [t for t, _ in transitions(ui, 32)]
    host_setup, host_hold = margins(miso, samples)
    assert (host_setup, host_hold) == margins(all_miso, samples)
    assert host_setup >= 5250 and host_hold >= CLK
    assert margins(mosi, samples) == (CLK, CLK)
    # CS high gap is four clocks per transaction, including the final gap.
    paid = sum((f[1] - f[0]) // CLK + 4 for f in frames)
    assert paid == 21_780 - 64 * drop
    return dict(host_sck=total, host_frames=frames, host_service_clocks=paid,
                host_miso_ps=[host_setup, host_hold], host_miso_edges_ps=[t - origin for t in miso])


def margins(times, samples):
    """Least time since a real transition, and until the next one."""
    setup, hold = [], []
    for t in samples:
        j = bisect_right(times, t)
        if j:
            setup.append(t - times[j - 1])
        if j < len(times):
            hold.append(times[j] - t)
    return min(setup), min(hold)


def check_spi(trace, origin):
    # Times are relative to the rising project edge just before origin.
    # Every output must launch on its declared cycle. Report propagation
    # per pin and polarity without rounding a wire interval to cycles.
    summary, pins = {}, {}
    reference = origin - PHASE
    out = trace["uo_out"]

    def launched(name, mask, cycles):
        changes = list(transitions(out, mask))
        assert len(changes) == len(cycles), (name, len(changes), len(cycles))
        delays = [[], []]
        for (t, value), cycle in zip(changes, cycles):
            dt = t - (reference + cycle * CLK)
            assert 0 <= 2 * dt < CLK, (name, cycle, dt)
            delays[bool(value)].append(dt)
        summary[name] = [[min(group), max(group)] for group in delays]
        pins[name] = [t - origin for t, _ in changes]
        return [t for t, _ in changes]

    assert out[0][1] & 7 == 6 and trace["ui_in"][0][1] & 3 == 2
    # CS low at cycle 19, first falling SCK six clocks later. Aligned
    # finish has JMP, JMP, NOP, CS after the last IN (four ticks).
    select, release = launched("cs", 4, [19, 19 + 9 + 2048 * 15])
    leading = [25 + 15 * i for i in range(2048)]
    sck = launched("sck", 2, [cycle + off for cycle in leading for off in (0, 6)])
    assert select < sck[0] < sck[-1] < release

    def changes(data):
        bits = [b >> i & 1 for b in data for i in range(7, -1, -1)]
        return [i for i, bit in enumerate(bits) if bit != (bits[i - 1] if i else 0)]

    mosi = launched("mosi", 1, [leading[i] for i in changes(TX)])
    miso = [t for t, _ in transitions(trace["ui_in"], 1)]
    assert miso == [sck[2 * i] + 2 * CLK for i in changes(RX)]
    pins["miso"] = [t - origin for t in miso]
    for i, t in enumerate(sck[1::2]):
        for levels, data in ((mosi, TX), (miso, RX)):
            assert bisect_right(levels, t) & 1 == data[i // 8] >> (7 - i % 8) & 1
    setup, hold = margins(mosi, sck[1::2])
    assert 2 * setup >= 11 * CLK and 2 * hold >= 17 * CLK
    rsetup, rhold = margins(miso, sck[1::2])
    assert 2 * rsetup >= 7 * CLK and 2 * rhold >= 21 * CLK
    return dict(spi_edges_ps=pins, spi_delays_ps=summary, spi_mosi_ps=[setup, hold],
                spi_miso_ps=[rsetup, rhold])


def check_peers(trace, origin, symbols, stretches):
    # Check the external UART at bit centers, including its exact extra
    # idle bit. Only bit boundaries may have a transition.
    bits = list(transitions(trace["ui_in"], 2))
    begin, period = origin + 40 * CLK + 3000, 8 * CLK
    assert bits[0][0] == begin and all((t - begin) % period == 0 for t, _ in bits)
    gap = begin + 360 * period + period // 2
    assert bits[bisect_right(bits, (gap, 2)) - 1][1] == 2
    assert bits[-1][0] < begin + (len(UART) * 10 + 1) * period
    for i, byte in enumerate(UART):
        t = begin + (10 * i + (i >= 36)) * period + period // 2
        word = 0
        for k in range(10):
            j = bisect_right(bits, (t + k * period, 2)) - 1
            word |= (bits[j][1] >> 1) << k
        assert word == 512 | (byte << 1)

    summary = check_spi(trace, origin)
    select, release = [origin + t for t in summary["spi_edges_ps"]["cs"]]

    # Count every completed I2C bit and attribute each low to its driver.
    expected = ("S" + i2c.byte(0xA4, "C", "T") + i2c.byte(0xF8, "C", "T") +
                "S" + i2c.byte(0xA5, "C", "T") +
                "".join(i2c.byte(b, "T", "-" if i == 15 else "C") for i, b in enumerate(DATA)) + "P")
    assert "".join(symbols) == expected and len(stretches) == 3
    bus = trace["uio_in"]
    assert select < begin < bus[1][0] < bus[-1][0] < release < begin + len(UART) * 10 * period
    timing = TIMING.pin_timings([(t, (v >> 3 & 1) | (v >> 1 & 2)) for t, v in bus])
    assert len(timing["period"]) == 19 * 9
    for name, values in timing.items():
        if name != "tBUF":          # only one STOP and no subsequent START
            assert min(values) >= TIMING.MINIMUM_PS[400][name]

    summary["uart_edges_ps"] = [t - origin for t, _ in bits]
    summary["i2c_min_ps"] = {k: min(v) for k, v in timing.items() if v}
    summary["i2c_edges_ps"] = {name: [[t - origin, v] for t, v in trace[name]]
                               for name in ("uio_in", "uio_oe", "ext_oe_d")}
    return summary


async def run(dut, image, first):
    assert CLK in (20_000, 20_834) and PROFILE.ncores == PROFILE.nbanks == 3
    await setup(dut)
    await Timer(3 * CLK + PHASE, unit="ps")
    spi = TimedSpi(dut, period=2 * CLK_NS, cs_gap=4 * CLK_NS)
    spi.set_low_inputs(2)
    dut.pull_up.value = i2c.BUS
    await configure(spi, load_fw(image, RX=17))
    bus = OdBus([3, 2])
    peer = BusEeprom(dut, bus, 3, 2, addr=0x52, stretch=500)
    symbols, stretches = [], []
    tasks = i2c.record(dut, symbols, stretches)
    tasks.append(cocotb.start_soon(peripheral(dut, spi)))
    trace = {}
    for name in ("ui_in", "uo_out", "uio_in", "uio_oe", "ext_oe_d"):
        trace[name] = []
        mask = 255 if name in ("ui_in", "uo_out") else i2c.BUS
        tasks.append(cocotb.start_soon(capture(getattr(dut, name), mask, trace[name])))
    try:
        await Timer(CLK, unit="ps")
        await spi.apply(host.start_writes(7))
        origin = now()
        sender = cocotb.start_soon(uart(spi))
        rx = await service(spi, first)
        end = now()
        assert sender.done()
        await sender
        states = [(await spi.read(a))[0] for a in STATUS]
        assert all(st & 0x70FF == 0x1000 for st in states), states
        flags, = await spi.read(sim.A_FSET)
        assert await spi.read(sim.A_CTRL) == [7]
        assert spipacked.decode(rx[0], 256) == RX
        assert rx[1] == [0, 0, 0, *DATA]
        summary = check_peers(trace, origin, symbols, stretches)
        guarded = image == "uart_rx_guarded"
        drop = guarded and first == 2781
        summary.update(check_host(trace, origin, end, first, drop, rx))
        lost = None
        if guarded:
            lost, = await spi.read(sim.core_reg(2, sim.C_R0 + 3))
            assert lost == int(drop)
        assert flags == (4 if drop else 0)
        expected_uart = UART
        if drop:
            expected_uart = UART[:32] + UART[36:]
        elif first == 2781:
            # Negative control beyond the ordinary receiver's blocking limit.
            expected_uart = UART[:35] + bytes([0xA3]) + UART[36:]
        assert b"".join(x.to_bytes(4, "little") for x in rx[2]) == expected_uart
        dut._log.info("%s first=%d RX words=%s flags=%d host SCK=%d",
                      image, first, list(map(len, rx)), flags, summary["host_sck"])
        target = os.environ.get("TRIO_TRACE_FILE")
        folder = os.environ.get("TRIO_TRACE_DIR")
        if target or folder:
            result = dict(image=image, first_clocks=first, clk_ps=CLK, host_phase_ps=PHASE,
                          service_ps=end - origin, flags=flags, lost_groups=lost, rx_words=rx, **summary)
            output = Path(target) if target else Path(folder) / f"{image}-{CLK}-{first}.json"
            output.parent.mkdir(parents=True, exist_ok=True)
            with output.open("x" if target else "w") as stream:
                stream.write(json.dumps(result, separators=(",", ":")) + "\n")
    finally:
        for task in tasks:
            task.cancel()
        peer.remove()


@cocotb.test(timeout_time=2, timeout_unit="ms")
async def test_guarded_nominal(dut):
    await run(dut, "uart_rx_guarded", 2560)


@cocotb.test(timeout_time=2, timeout_unit="ms")
@cocotb.parametrize(first=[2780, 2781])
async def test_guarded_boundary(dut, first):
    await run(dut, "uart_rx_guarded", first)


@cocotb.test(timeout_time=2, timeout_unit="ms")
@cocotb.parametrize(first=[2560, 2780, 2781])
async def test_packed_control(dut, first):
    await run(dut, "uart_rx_packed", first)


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_guarded_tail(dut):
    """At a known idle boundary, read the unfinished group without consuming it."""
    await setup(dut)
    await Timer(3 * CLK + PHASE, unit="ps")
    spi = TimedSpi(dut, period=2 * CLK_NS, cs_gap=4 * CLK_NS)
    spi.set_low_inputs(2)
    program = load_fw("uart_rx_guarded", RX=17)
    await spi.apply(host.load_program(2, program, profile=PROFILE, in_pins=17, clkdiv=256))
    await spi.apply(host.start_writes(4))
    await uart(spi, UART[:43])
    assert await spi.read(sim.A_FSET) == [4]
    r1 = sim.core_reg(2, sim.C_R0 + 1)
    remain, _, lost, isr = await spi.read(r1, 4)
    assert (remain, lost, isr) == (0, 2, 0x2A292800)
    words = await spi.read(FIFO[2], 8, fixed=True)
    assert b"".join(x.to_bytes(4, "little") for x in words) == UART[:32]
    state, = await spi.read(STATUS[2])
    assert state & 0x70FF == 0x1000
    await uart(spi, UART[43:44])
    assert await spi.read(FIFO[2]) == [0x2B2A2928]
    remain, _, lost, isr = await spi.read(r1, 4)
    assert (remain, lost, isr) == (3, 2, 0)
    assert await spi.read(sim.A_FSET) == [4]
