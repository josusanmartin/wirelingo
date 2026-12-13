"""Packed UART with explicit group loss. Public bus accesses clock the peer too."""
from pathlib import Path

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost
from pe.profile import PKG3
from test_uart import _PinTimeline


CORE, RX = 2, 17
FW = Path(__file__).resolve().parents[2] / "firmware"
FIFO = sim.core_reg(CORE, sim.C_FIFO)
R1 = sim.core_reg(CORE, sim.C_R0 + 1)
R3 = sim.core_reg(CORE, sim.C_R0 + 3)
ISR = sim.core_reg(CORE, sim.C_ISR)


def start(divider=256):
    m = ModelHost(ncores=3, nbanks=3)
    m.ui = 2
    program = asm.assemble((FW / "uart_rx_guarded.pasm").read_text(), dict(RX=RX))
    assert len(program.words) == 22
    m.apply(host.load_program(CORE, program, in_pins=RX, profile=PKG3, clkdiv=divider))
    m.start(1 << CORE)
    return m, program


def level(m, bit, clocks):
    m.ui = bit << 1
    m.step(clocks)


def emit(m, data):
    for value in data:
        for bit in [0] + [(value >> n) & 1 for n in range(8)] + [1]:
            level(m, bit, 8)


def drain(m):
    words = m.pop_all(CORE)
    return b"".join(x.to_bytes(4, "little") for x in words)


@pytest.mark.parametrize("pop_at", [67, 68, 69, 70, 71, 72, 73, None])
def test_room_at_d71(pop_at):
    """A snap is only a reservation. The decision sees room after commit."""
    m, _ = start()
    m.step(16)
    data = bytes(range(40))
    emit(m, data[:35])
    # One read reserved well before the fourth byte's last bit.
    events = bytes([0] + [(data[35] >> k) & 1 for k in range(8)] + [1])
    first = b""
    for t in range(80):
        m.ui = events[t // 8] << 1
        if t == 0:
            word = m.snap(FIFO)
            assert word == 0x03020100
        elif pop_at is not None and t == 2 + pop_at:
            m.commit(FIFO)
            first = word.to_bytes(4, "little")
        elif t == 78:
            m.cancel()
        else:
            m.step()
    lost = pop_at is None or pop_at >= 71
    assert first + drain(m) == (data[:32] if lost else data[:36])
    assert m.read(sim.A_FSET) == (4 if lost else 0)
    assert m.read(R3) == int(lost)
    emit(m, data[36:])
    assert drain(m) == data[36:]
    assert m.read(R3) == int(lost)
    assert m.read(sim.A_FSET) == (4 if lost else 0)


@pytest.mark.parametrize("n", [1, 2, 3])
def test_partial_and_false_starts_after_overflow(n):
    m, _ = start()
    m.step(16)
    data = bytes((k * 19 + 0xAC) & 255 for k in range(56))
    emit(m, data[:48 + n])
    assert m.read(R3) == 4
    assert drain(m) == data[:32]
    for width in range(1, 5):
        level(m, 0, width)
        level(m, 1, 100)
    assert not drain(m)
    assert 3 - m.read(R1) == n
    assert m.read(ISR).to_bytes(4, "little") == bytes(4 - n) + data[48:48 + n]
    emit(m, data[48 + n:])
    assert drain(m) == data[48:]
    assert m.read(R1) == 3 and m.read(ISR) == 0
    assert m.read(sim.A_FSET) == 4
    m.write(sim.A_FCLR, 4)
    assert m.read(sim.A_FSET) == 0 and m.read(R3) == 4


@pytest.mark.parametrize("full", [False, True])
def test_bad_stop_and_recovery(full):
    m, _ = start()
    m.step(16)
    data = bytes(range(44))
    emit(m, data[:35] if full else data[:3])
    level(m, 0, 200)
    level(m, 1, 24)
    assert m.read(sim.A_FSET) == (5 if full else 1)
    assert m.read(R3) == int(full)
    assert drain(m) == (data[:32] if full else data[:3] + bytes([0]))
    m.write(sim.A_FCLR, 4)
    emit(m, data[36:])
    assert drain(m) == data[36:]
    assert m.read(sim.A_FSET) == 1 and m.read(R3) == int(full)


@pytest.mark.parametrize("ppm,phase", [(-30000, 37), (0, 0), (30000, 5)])
def test_samples_and_progress_across_overflow(ppm, phase):
    """True baud error with alternating two-clock jitter, fixed start phase."""
    data = bytes((53 * i + 0x80) & 255 for i in range(40))
    source = _PinTimeline(512 + phase, ppm, 2)
    for b in data:
        source.frame(b)
    source.finish()
    m, program = start(host.clkdiv_for(48_000_000, 8 * 115200))
    chip = m.chip
    core = chip.cores[CORE]
    sample = program.labels["bitloop"]
    start_pc, stop_pc = program.labels["start"], program.labels["stop"]
    frames, groups = [], []
    rearm = None
    # Observe executed instructions only. The precomputed peer does not
    # depend on the receiver and the host does not drain until the end.
    while chip.cycle < int(source.cursor) + 1024:
        cycle = chip.cycle
        m.ui = source.level(cycle) << 1
        if chip.enable & 4 and not (core.cnt or core.dcnt):
            pc = core.pc & 255
            pin = chip.pins_in() >> RX & 1
            if rearm is not None:
                assert pc == start_pc and core.ticks == rearm
                rearm = None
            if pc == stop_pc:
                rearm = core.ticks + 1
            if pc in (program.labels["last"] + 2, program.labels["drop"]):
                assert core.ticks == frames[-1][0] + 72
                groups.append((len(frames), pc == program.labels["drop"]))
            if pc == start_pc and not pin:
                frames.append([core.ticks, []])
            if pc in (start_pc + 1, sample, stop_pc):
                window = source.window(cycle - 2)
                assert window and window["level"] == pin
                assert window["frame"] == len(frames) - 1
                assert window["begin"] < cycle - 2 < window["end"]
                origin, checks = frames[-1]
                checks.append((core.ticks - origin, window["slot"]))
        m.step()
    assert rearm is None and len(frames) == len(data)
    assert groups == [(n, n > 32) for n in range(4, len(data) + 1, 4)]
    for _, checks in frames:
        assert checks == [(4 + i * 8, i) for i in range(10)]
    assert drain(m) == data[:32]
    assert m.read(sim.A_FSET) == 4 and m.read(R3) == 2
    assert m.read(R1) == 3 and m.read(ISR) == 0


def test_counter_wrap_keeps_loss_flag():
    m, _ = start()
    m.step(16)
    data = bytes(range(36))
    emit(m, data[:32])
    # Seed via the public register at idle to reach wrap on the next loss.
    m.write(R3, 0xFFFF)
    emit(m, data[32:])
    assert m.read(R3) == 0 and m.read(sim.A_FSET) == 4
    assert drain(m) == data[:32]


def test_restart_discards_partial_but_preserves_fifos_and_flags():
    m, _ = start()
    m.step(16)
    data = bytes(range(39))
    emit(m, data)
    assert m.read(R1) == 0 and m.read(R3) == 1
    m.start(1 << CORE)
    m.step(16)
    assert m.read(R1) == 3 and m.read(R3) == 0 and m.read(ISR) == 0
    assert m.read(sim.A_FSET) == 4
    assert drain(m) == data[:32]
    m.write(sim.A_FCLR, 4)
    emit(m, data[-4:])
    assert drain(m) == data[-4:] and m.read(sim.A_FSET) == 0
