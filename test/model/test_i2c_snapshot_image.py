"""What the autonomous I2C snapshot generator (docs/i2c-autonomous/image.py)
accepts and refuses, on la_capture FIFO records built here by hand: an
unfinished capture, a read that does not end on the controller's NACK, and a
register that reads two ways are refused; a register that was written between
two reads is not a contradiction."""

import importlib.util
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[2]
IMAGE = ROOT / "docs/i2c-autonomous/image.py"
spec = importlib.util.spec_from_file_location("i2c_snapshot_image", IMAGE)
image = importlib.util.module_from_spec(spec)
spec.loader.exec_module(image)

S, P = ("S",), ("P",)


def B(value, ack=True):
    return ("B", value, ack)


def read(pointer, data, address=0xa4):
    """Pointer write, repeated START, read; data is [(byte, controller ACKs it)]."""
    return [S, B(address), B(pointer), S, B(address | 1)] + [B(v, ack) for v, ack in data] + [P]


def records(script):
    """Open-drain bus states as la_capture records: SDA is bit 0, SCL bit 1."""
    words = [0xf0030000]                    # initial SDA and SCL high
    levels = 3

    def bus(sda, scl):
        nonlocal levels
        state = (scl << 1) | sda
        if state != levels:
            words.append(0xff000000 | state << 16 | 0xffe0)
            levels = state

    for item in script:
        if item == S:
            if levels != 3:                 # a repeated START: SDA up while SCL is low
                bus(1, 0)
            bus(1, 1)
            bus(0, 1)
            bus(0, 0)
        elif item == P:
            bus(0, 0)
            bus(0, 1)
            bus(1, 1)
        else:
            _, value, ack = item
            for bit in [(value >> i) & 1 for i in range(7, -1, -1)] + [int(not ack)]:
                bus(bit, 0)
                bus(bit, 1)
                bus(bit, 0)
    return words


def test_repeated_observation_and_final_nack():
    raw = records(read(255, [(0x12, True), (0x34, False)]) + read(0, [(0x34, False)]))
    assert image.observed_registers(raw) == (0x52, {255: 0x12, 0: 0x34})


def test_the_archived_capture_still_gives_the_archived_image():
    import json
    words = [int(w, 16) for w in (ROOT / "docs/i2c-autonomous/capture.hex").read_text().split()]
    record = json.loads((ROOT / "docs/i2c-autonomous/functional.json").read_text())
    address, registers = image.observed_registers(words)
    assert address == record["address"]
    assert {str(k): v for k, v in registers.items()} == record["observed_registers"]


def test_changing_register_cannot_form_a_static_snapshot():
    raw = records(read(5, [(0x42, False)]) + read(5, [(0x43, False)]))
    with pytest.raises(ValueError, match="conflicting.*0x05"):
        image.observed_registers(raw)


def test_a_register_written_between_two_reads_keeps_the_later_value():
    write = [S, B(0xa4), B(5), B(0x43), P]
    raw = records(read(5, [(0x42, False)]) + write + read(5, [(0x43, False)]))
    assert image.observed_registers(raw) == (0x52, {5: 0x43})
    # the target refused the data byte: nothing was stored, so the two reads do contradict
    refused = [S, B(0xa4), B(5), B(0x43, False), P]
    raw = records(read(5, [(0x42, False)]) + refused + read(5, [(0x43, False)]))
    with pytest.raises(ValueError, match="conflicting.*0x05"):
        image.observed_registers(raw)


def test_addressless_trailing_start_cannot_hide_truncation():
    raw = records(read(0, [(0x42, False)]) + [S])
    with pytest.raises(ValueError, match="complete transfer"):
        image.observed_registers(raw)


@pytest.mark.parametrize("data", [[(0x42, False), (0xff, False)], [(0x42, True)], []])
def test_read_must_end_on_its_final_nack(data):
    with pytest.raises(ValueError, match="NACK"):
        image.observed_registers(records(read(0, data)))
