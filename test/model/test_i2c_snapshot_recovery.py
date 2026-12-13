"""A read-only target must discard a partial address or register pointer on a bus boundary."""

import importlib.util
from pathlib import Path

import pytest

from pe import asm, host, i2cbus, sim
from pe.modelhost import ModelHost
from pe.profile import PKG3

DEMO = Path(__file__).resolve().parents[2] / "docs/i2c-autonomous"


# Other judge demos also have an image.py; select this demo by file path.
spec = importlib.util.spec_from_file_location("snapshot_image", DEMO / "image.py")
image = importlib.util.module_from_spec(spec)
spec.loader.exec_module(image)


@pytest.mark.parametrize("field", ["address", "pointer"])
@pytest.mark.parametrize("ending", ["STOP", "repeated START"])
@pytest.mark.parametrize("prefix_bits", range(1, 8))
def test_interrupted_read(monkeypatch, field, ending, prefix_bits):
    monkeypatch.syspath_prepend(str(DEMO))
    from recovery import interrupted_read

    mh = ModelHost(ncores=3, nbanks=3)
    mh.pull_up = image.BUS
    mh.write(sim.A_POUT, image.BUS)
    mh.write(sim.A_OD, image.BUS)
    mh.apply(host.pin_owner_writes({image.SDA: 1, image.SCL: 1}, profile=PKG3))
    address, pointer, value = 0x52, 0x12, 0x5a
    program = asm.assemble(image.assembly(address, {pointer: value}))
    mh.apply(host.load_program(1, program, profile=PKG3, out_pins=(image.SDA, 1), in_pins=image.SDA))
    mh.start(2)
    mh.step(100)
    master = i2cbus.Master(mh.bus_uio, image.SDA, image.SCL, half=62)
    transaction = interrupted_read(master, address, pointer, field, prefix_bits, ending)
    while True:
        try:
            clocks = next(transaction)
        except StopIteration as done:
            assert done.value == [value]
            break
        mh.ext_oe = master.low
        mh.step(clocks)
