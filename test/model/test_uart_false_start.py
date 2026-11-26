"""The packed and declared-length UART receivers read the start bit again at
D+4, as uart_rx does (docs/fault-testing.md, finding 1): a low pulse on the
idle line that is over by then is no frame. Cycle model, the 3-core geometry,
an integer divider of 4 clocks per tick so that pulse widths are exact.

The stream is 12 80 00 a5 with a pulse before the first and the third byte.
Without the check each pulse was taken for a frame of 0xFF with a good STOP:
the word read ff8012ff instead of a5008012, no flag was set, and the declared
captures counted the pulses as bytes and halted two bytes early. A test
below takes the check out again and requires exactly that.

The last test is why docs/uart-rx-timing.md keeps its tables: they were
measured on the images from before the check, and on lines without a glitch
the old and the new image are the same clock for clock in everything a host
or a pin can see (ISR, shift count, RX FIFO, flags, HALT, fault, R1, R2).
"""
import pathlib
import re

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost
from pe.profile import PKG3
from test_uart import _PinTimeline

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
RX, DIV = 16, 4
PAYLOAD = bytes((0x12, 0x80, 0x00, 0xa5))
GOOD, PULSES_AS_BYTES = 0xa5008012, 0xff8012ff
PROGRAMS = [("uart_rx_packed", 0, 13), ("uart_rx_capture", 0, 19), ("uart_rx_capture_peer", 1, 19)]
CHECK = "    jmp pin RX, start               ; D"       # also the STOP check's line, further down


def source(name):
    return (FW / f"{name}.pasm").read_text()


def receive(name, core, text, pulse_clocks, phase=0, gap_ticks=90):
    """(RX words, HALT, fault, flags, R1) after the stream; pulses of
    pulse_clocks before bytes 1 and 3, each followed by gap_ticks of idle."""
    mh = ModelHost(ncores=PKG3.ncores, nbanks=PKG3.nbanks)
    mh.ui = 1
    mh.apply(host.load_program(core, asm.assemble(text, {"RX": RX}), in_pins=RX, clkdiv=DIV << 8, profile=PKG3))
    declared = name != "uart_rx_packed"
    if declared:
        mh.write(sim.core_reg(core, sim.C_R0 + 1), len(PAYLOAD))
        mh.write(sim.core_reg(core, sim.C_R0 + 2), len(PAYLOAD) % 4)
    mh.start(1 << core)
    mh.step(20 * DIV + phase)
    for index, byte in enumerate(PAYLOAD):
        if index in (0, 2) and pulse_clocks:
            mh.ui = 0
            mh.step(pulse_clocks)
            mh.ui = 1
            mh.step(gap_ticks * DIV)
        for bit in [0] + [(byte >> k) & 1 for k in range(8)] + [1]:
            mh.ui = bit
            mh.step(8 * DIV)
    mh.step(16 * DIV)
    status = mh.read(sim.core_reg(core, sim.C_STATUS))
    words = [mh.read(sim.core_reg(core, sim.C_FIFO), pop=True) for _ in range((status >> 4) & 15)]
    return words, bool(status & (1 << 13)), bool(status & (1 << 14)), mh.chip.flags, mh.chip.cores[core].r[1]


def clean(name):
    """What the stream gives with no pulse: the word, HALT if the length was declared, R1 counted down."""
    return [GOOD], name != "uart_rx_packed", False, 0, 0


@pytest.mark.parametrize("name,core,size", PROGRAMS)
def test_a_pulse_of_up_to_four_ticks_is_no_frame(name, core, size):
    text = source(name)
    assert len(asm.assemble(text, {"RX": RX}).words) == size        # the check cost no word
    assert receive(name, core, text, 0) == clean(name)
    for ticks in (1, 2, 3, 4):
        for phase in range(DIV):                                    # every clock phase of the tick
            assert receive(name, core, text, ticks * DIV, phase) == clean(name), (ticks, phase)


@pytest.mark.parametrize("name,core,size", PROGRAMS)
def test_a_pulse_of_five_ticks_is_a_start_bit(name, core, size):
    """Low at mid-bit is a start bit by the book: the pulse is a frame of 0xFF
    with a good STOP, as it is for uart_rx. No flag: nothing on the wire was wrong."""
    for phase in range(DIV):
        words, halted, fault, flags, _ = receive(name, core, source(name), 5 * DIV, phase)
        assert (words, fault, flags) == ([PULSES_AS_BYTES], False, 0), phase


@pytest.mark.parametrize("name,core,size", PROGRAMS)
def test_a_frame_right_after_a_dropped_pulse_is_received(name, core, size):
    for gap in (0, 1, 2, 3, 4, 5, 8, 12, 16, 24):
        assert receive(name, core, source(name), 3 * DIV, gap_ticks=gap) == clean(name), gap


@pytest.mark.parametrize("name,core,size", PROGRAMS)
def test_without_the_check_the_pulse_is_a_byte(name, core, size):
    """The check replaced by a NOP in the same tick: same length and timing,
    and the stream reads as it did before the fix."""
    text = source(name)
    assert 0 < text.index(CHECK) < text.index("bitloop:")           # the first one is the start check
    mutant = text.replace(CHECK, "    nop                             ; D", 1)
    real, changed = (asm.assemble(t, {"RX": RX}).words for t in (text, mutant))
    assert len(real) == len(changed) and sum(a != b for a, b in zip(real, changed)) == 1
    assert receive(name, core, mutant, 0) == clean(name)            # a clean line: no difference
    words, halted, fault, flags, r1 = receive(name, core, mutant, 1 * DIV)
    assert (words, fault, flags) == ([PULSES_AS_BYTES], False, 0)   # wrong bytes, and nothing says so
    if name != "uart_rx_packed":
        assert halted and r1 == 0                                   # the two pulses were counted as bytes


# ---- on a clean line nothing moved

BEFORE = {      # the images before the check, RX = 16: the words docs/uart-rx-timing.md's figures were measured on
    "uart_rx_packed": (0x08008300, 0x08018300, 0x40500007, 0x10020001, 0x00008007, 0x48012001, 0x00200003,
                       0x30041000, 0x30041000, 0x301c1000, 0x00024001, 0x58000000, 0x08008300),
    "uart_rx_capture": (0x08008300, 0x08018300, 0x40500007, 0x10020001, 0x00008007, 0x48012001, 0x00200003,
                        0x48016001, 0x0000840d, 0x301c1000, 0x00024001, 0x58000000, 0x08008300, 0x301c1000,
                        0x00024010, 0x58000000, 0x00008812, 0x20020000, 0x60000000),
    "uart_rx_capture_peer": (0x08008300, 0x08018300, 0x40500007, 0x10020001, 0x00008007, 0x48012001, 0x00200003,
                             0x48016001, 0x0000840d, 0x301c1000, 0x00024001, 0x58000006, 0x08008300, 0x301c1000,
                             0x00024010, 0x58000006, 0x00008812, 0x20020000, 0x60000000),
}


def before_the_check(name):
    """Today's source with the two edits undone; it must assemble to BEFORE's words."""
    code = "\n".join(line.split(";")[0].rstrip() for line in source(name).splitlines())
    code, a = re.subn(r"wait 0 pin RX\s+\[3\]\n\s+jmp pin RX, start\n\s+ldi r0, 7\s+\[6\]",
                      "wait 0 pin RX\n    ldi r0, 7 [10]", code)
    code, b = re.subn(r"jmp r0--, bitloop\s+\[5\]", "sub r0, 1\n    jmp bitloop [4]", code)
    assert (a, b) == (1, 1)
    assert tuple(asm.assemble(code, {"RX": RX}).words) == BEFORE[name]
    return code


def stream(kind):
    """Pin timelines of test_uart.py's kind: 115200 baud at 48 MHz, the divider the page uses."""
    if kind == "slow":                                  # -3 %, eight bytes
        line, data = _PinTimeline(4096, -30000, 0), bytes.fromhex("00ff55aa5ac319e7")
        for byte in data:
            line.frame(byte)
    elif kind == "fast, jitter":                        # +3 %, +-2 clocks, seven bytes: a partial last word
        line, data = _PinTimeline(4096 + 51, 30000, 2), bytes.fromhex("00ff55aa5ac319")
        for byte in data:
            line.frame(byte)
    else:                                               # a low STOP, a break, then three good bytes
        line, data = _PinTimeline(4096, 0, 0), bytes.fromhex("a55aff00")
        line.frame(data[0], stop=0)
        line.gap(12, 0)
        line.gap(2, 1)
        for byte in data[1:]:
            line.frame(byte)
    line.finish()
    return line, len(data)


def observed(name, core, text, line, length):
    mh = ModelHost(ncores=PKG3.ncores, nbanks=PKG3.nbanks)
    mh.ui = 1
    mh.apply(host.load_program(core, asm.assemble(text, {"RX": RX}), in_pins=RX, profile=PKG3,
                               clkdiv=host.clkdiv_for(48000000, 8 * 115200)))
    if name != "uart_rx_packed":
        mh.write(sim.core_reg(core, sim.C_R0 + 1), length)
        mh.write(sim.core_reg(core, sim.C_R0 + 2), length % 4)
    mh.start(1 << core)
    chip, c, seen = mh.chip, mh.chip.cores[core], []
    while chip.cycle < int(line.cursor) + 1024:
        mh.ui = line.level(chip.cycle)
        mh.step()
        seen.append((c.isr, c.isr_cnt, tuple(c.rxf), chip.flags, c.halted, c.fault, c.r[1], c.r[2]))
    return seen


@pytest.mark.parametrize("kind", ["slow", "fast, jitter", "bad STOP and break"])
@pytest.mark.parametrize("name,core,size", PROGRAMS)
def test_a_clean_line_is_received_clock_for_clock_as_before(name, core, size, kind):
    line, length = stream(kind)
    now = observed(name, core, source(name), line, length)
    then = observed(name, core, before_the_check(name), line, length)
    assert len(now) > 20000 and now[-1][2]              # something was received
    assert now == then
