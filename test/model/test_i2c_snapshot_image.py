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


# ---- the replay target itself, on the cycle model

def _target():
    """The snapshot target (register 0 = 0x5a at 0x52) on core 1 of a 3-core
    model, and a pin-level controller on the same open-drain pins."""
    from pe import asm, host, i2cbus, sim
    from pe.modelhost import ModelHost
    from pe.profile import PKG3
    mh = ModelHost(ncores=3, nbanks=3)
    mh.pull_up = image.BUS
    mh.write(sim.A_POUT, image.BUS)
    mh.write(sim.A_OD, image.BUS)
    mh.apply(host.pin_owner_writes({image.SDA: image.CORE, image.SCL: image.CORE}, profile=PKG3))
    program = asm.assemble(image.assembly(0x52, {0: 0x5a}))
    mh.apply(host.load_program(image.CORE, program, profile=PKG3, out_pins=(image.SDA, 1), in_pins=image.SDA))
    mh.start(1 << image.CORE)
    mh.step(100)
    controller = i2cbus.Master(mh.bus_uio, image.SDA, image.SCL, half=62)

    def go(steps):
        try:
            while True:
                clocks = next(steps)
                mh.ext_oe, mh.uio = controller.low, 0
                mh.step(clocks)
        except StopIteration as done:
            return done.value

    def read_register_0():
        """[address ACK, pointer ACK, read-address ACK, byte], cut at the first NACK."""
        go(controller._start())
        got = [go(controller._write_byte(0xa4))]
        if got[0]:
            got.append(go(controller._write_byte(0)))
            go(controller._start())
            got.append(go(controller._write_byte(0xa5)))
            got.append(go(controller._read_byte(False)))
        go(controller._stop())
        return got

    return controller, go, read_register_0


GOOD = [True, True, True, 0x5a]


@pytest.mark.parametrize("ending", ["repeated START", "STOP"])
def test_read_after_an_abandoned_address(ending):
    controller, go, read_register_0 = _target()
    assert read_register_0() == GOOD                    # control: no interruption
    for bits in range(1, 8):
        controller, go, read_register_0 = _target()
        go(controller._start())
        for bit in format(0xa4, "08b")[:bits]:
            go(controller._bit(int(bit)))
        if ending == "STOP":
            go(controller._stop())
        # (a repeated START is simply the START of the next transfer)
        first, second, third = read_register_0(), read_register_0(), read_register_0()
        assert (first, second, third) == (GOOD, GOOD, GOOD), (ending, bits)


@pytest.mark.parametrize("ending", ["repeated START", "STOP"])
def test_read_after_an_abandoned_pointer(ending):
    controller, go, read_register_0 = _target()
    go(controller._start())
    assert go(controller._write_byte(0xa4))
    for bit in (0, 0, 0):
        go(controller._bit(bit))
    if ending == "STOP":
        go(controller._stop())
    assert read_register_0() == GOOD
    assert read_register_0() == GOOD


def test_require_fresh_evidence_after_last_accepted_data_write():
    before = read(5, [(0x42, False)])
    write = [S, B(0xa4), B(5), B(0x43), P]
    with pytest.raises(ValueError, match="after the target's last accepted data write"):
        image.observed_registers(records(before + write))


@pytest.mark.parametrize("nack_tail", [False, True])
def test_accepted_write_invalidates_all_prior_observations(nack_tail):
    before = read(5, [(0x42, True), (0x34, False)])
    write = [S, B(0xa4), B(5), B(0x43)]
    if nack_tail:
        write.append(B(0x77, False))
    write.append(P)

    # Another pointer write establishes which register is read. The older
    # observation at 6 is still stale, including when the final write byte was NACKed.
    after = read(5, [(0x43, False)])
    assert image.observed_registers(records(before + write + after)) == (0x52, {5: 0x43})


def test_refused_data_and_writes_to_another_target_preserve_observations():
    before = read(5, [(0x42, True), (0x34, False)])
    refused = [S, B(0xa4), B(5), B(0x43, False), P]
    other = [S, B(0xa6), B(5), B(0x43), P]
    assert image.observed_registers(records(before + refused + other)) == (0x52, {5: 0x42, 6: 0x34})
    with pytest.raises(ValueError, match="conflicting.*0x05"):
        image.observed_registers(records(before + refused + other + read(5, [(0x43, False)])))


def test_invalidating_a_read_target_does_not_make_a_multi_target_capture_unambiguous():
    before = read(5, [(0x42, False)]) + read(7, [(0x11, False)], address=0xa6)
    write_to_second = [S, B(0xa6), B(7), B(0x12), P]
    with pytest.raises(ValueError, match="one target"):
        image.observed_registers(records(before + write_to_second))


@pytest.mark.parametrize("payload", [
    [B(5), B(0x66, False), B(0x77)],
    [B(5, False), B(0x77)],
])
def test_later_ack_invalidates_evidence_even_after_a_nack(payload):
    raw = records(read(5, [(0x42, False)]) + [S, B(0xa4), *payload, P])
    with pytest.raises(ValueError, match="after the target's last accepted data write"):
        image.observed_registers(raw)


@pytest.mark.parametrize("address", [0x00, 0x07, 0x78, 0x7a, 0x7b, 0x7f])
def test_reserved_header_cannot_be_learned_as_a_register_target(address):
    raw = records(read(0x52, [(0x71, False)], address=address << 1))
    with pytest.raises(ValueError, match="ordinary 7-bit"):
        image.observed_registers(raw)
    with pytest.raises(ValueError, match="ordinary 7-bit"):
        image.assembly(address, {0x52: 0x71})


@pytest.mark.parametrize("address", [0x08, 0x77])
def test_unanswered_reserved_probe_preserves_a_seven_bit_target(address):
    probe = [S, B(0xf4, False), P]
    raw = records(probe + read(0x12, [(0x71, False)], address=address << 1))
    assert image.observed_registers(raw) == (address, {0x12: 0x71})
