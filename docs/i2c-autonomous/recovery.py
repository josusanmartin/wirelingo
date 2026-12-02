"""Pin-level controller traffic for an interrupted read-only I²C snapshot."""


def interrupted_read(master, address, pointer, field, prefix_bits, ending):
    """Return the next read byte. An incomplete pointer must leave the saved pointer intact."""
    yield from master._start()
    assert (yield from master._write_byte(address << 1))
    assert (yield from master._write_byte(pointer))
    yield from master._stop()

    yield from master._start()
    if field == "pointer":
        assert (yield from master._write_byte(address << 1))
        partial = pointer ^ 0xFF
    else:
        partial = address << 1
    for shift in range(7, 7 - prefix_bits, -1):
        yield from master._bit((partial >> shift) & 1)
    if ending == "STOP":
        yield from master._stop()

    yield from master._start()
    result = yield from master._read(address, 1)
    yield from master._stop()
    return result
