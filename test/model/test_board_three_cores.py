"""What the demo-board bundle adds for the 3-core release chip, on the cycle
model through the unmodified board driver (evidence level: model):
bringup.three_cores() (UART on cores 0 and 1, SPI on core 2, at once),
bringup.usb_enum(pe, speed, ep1=True) (firmware/usb_enum_ep1.pasm, a v0.3
program, reporting what is wired to ui[4:0]) and the generated
protoemu_fw3.py that holds their images. The last test imports the board
files under a real MicroPython with a small heap, when one is installed."""
import os
import pathlib
import shutil
import subprocess
import sys

import pytest

from pe import mpy_bundle, sim, usbdev, usbenum
from pe.usbfs import FsControlHost
from pe.usbhost import ControlHost
from test_board_inputs import board, sdk  # noqa: F401  (the SDK stand-in)
from test_micropython_driver import bringup, protoemu, protoemu_fw

import protoemu_fw3  # noqa: E402  (tools/micropython, on the path through test_micropython_driver)

ROOT = pathlib.Path(__file__).resolve().parents[2]
MPY = ROOT / "tools" / "micropython"
DEV = usbdev.DEVICE_DESC
CFG = bytes([9, 2, 25, 0, 1, 1, 0, 0x80, 50,
             9, 4, 0, 0, 1, 0xFF, 0, 0, 0,
             7, 5, 0x81, 3, 8, 0, 10])          # with endpoint 0x81: interrupt IN (as test_usb_enum_ep1.py)


def configure(h, addr):
    assert h.get_descriptor(0, 1, 8) == DEV[:8]
    h.control_write(0, bytes([0x00, 5, addr, 0, 0, 0, 0, 0]))
    assert h.get_descriptor(addr, 1, 18) == DEV
    h.control_write(addr, bytes([0x00, 9, 1, 0, 0, 0, 0, 0]))


def test_generated_module_is_current_and_the_main_bundle_did_not_grow(monkeypatch, capsys):
    monkeypatch.setattr(sys, "argv", ["pe.mpy_bundle", "--check"])
    mpy_bundle.main()                                         # SystemExit if any generated file is stale
    assert "matches" in capsys.readouterr().out
    images = mpy_bundle.v3_images()
    assert {k: getattr(protoemu_fw3, k) for k in images} == images
    assert len(images["USB_ENUM_EP1_LOW"]["writes"][0][1]) == 256      # the whole first bank
    assert images["SPI_LOOP_C2"]["core"] == 2 and images["SPI_LOOP_C2"]["base"] == 512
    assert not hasattr(protoemu_fw, "USB_ENUM_EP1_LOW")
    assert (MPY / "protoemu_fw.py").stat().st_size == 29762 and (MPY / "protoemu_fw3.py").stat().st_size < 6000


def test_three_cores_run_two_protocols_at_once(sdk):  # noqa: F811
    tt = board(sdk)
    pe = bringup.setup()
    seen = []
    push = pe.push

    def watched(core, word, *a, **k):                         # what is enabled whenever the host feeds a FIFO
        seen.append((core, tt.mh.chip.enable))
        return push(core, word, *a, **k)
    pe.push = watched
    uart, spi = bytes(range(0x30, 0x50)), bytes((7 * i + 1) & 0xFF for i in range(40))
    assert bringup.three_cores(pe, uart, spi) == (uart, spi)
    assert {c for c, _ in seen} == {0, 2} and all(en == 0b111 for _, en in seen)
    order = [c for c, _ in seen]
    assert order.index(2) < len(order) - order[::-1].index(0) - 1          # SPI bytes went out before the last UART byte
    assert tt.mh.chip.enable == 0 and not any(c.fault for c in tt.mh.chip.cores)
    assert tt.mh.chip.pin_owner[24:27] == [0, 0, 0]                        # the virtual pins are handed back
    assert bringup.three_cores(pe) == (b"three cores", b"\x9f\x00\xa5\x5a")  # defaults, and it runs twice


def test_three_cores_needs_the_three_core_chip(sdk):  # noqa: F811
    board(sdk, ncores=2)
    pe = bringup.setup()
    with pytest.raises(ValueError, match="needs a chip with 3 cores and banks \\(this driver has 2 and 2\\)"):
        bringup.three_cores(pe)


@pytest.mark.parametrize("speed", ["low", "full"])
def test_usb_enum_ep1_reports_the_released_inputs(sdk, speed):  # noqa: F811
    """A PC enumerates the device and reads endpoint 1: the report is what an
    external device drives on ui[4:0], which reaches the chip because the
    helper released those pins."""
    tt = board(sdk)
    pe = bringup.setup()
    tt.ext_ui = 0b10110                                       # DIP switches, say
    bringup.usb_enum(pe, speed, ep1=True)
    assert [getattr(tt.pins, "ui_in%d" % i).mode for i in range(8)] == [0] * 5 + [1] * 3
    mh = tt.mh
    assert mh.chip.imem[:256] == usbenum.assemble(speed, (ROOT / "firmware/usb_enum_ep1.pasm").read_text()).words
    mh.pull_up = 0b10
    mh.step(100)
    h = ControlHost(mh) if speed == "low" else FsControlHost(mh, ipd_bits=2.0, ack_bits=2.0)
    configure(h, 5)
    assert h.get_descriptor(5, 2, CFG[2]) == CFG              # the configuration with endpoint 0x81
    assert h.data_in(5, 0, endp=1) == bytes([0b10110, 0])
    tt.ext_ui = 0b00001
    tt.settle()
    mh.step(20)
    assert h.data_in(5, 1, endp=1) == bytes([0b00001, 0])
    assert bringup.usb_enum_state(pe) == dict(address=5, configured=True, pending_address=False, stalled=False)
    assert h.get_descriptor(5, 1, 18) == DEV


def test_usb_enum_ep1_refuses_a_v02_chip(sdk):  # noqa: F811
    tt = board(sdk, ncores=2)
    pe = bringup.setup()
    tt.mh.chip.read = lambda addr, read=tt.mh.chip.read: sim.ID_V2 if addr == sim.A_ID else read(addr)
    with pytest.raises(ValueError, match=r"needs a v0\.3\+ chip .*this one reads 50450002"):
        bringup.usb_enum(pe, "low", ep1=True)
    bringup.usb_enum(pe, "low")                               # the v0.2 device still loads


MPY_SCRIPT = """
import bringup          # as on the board: this imports protoemu_fw and protoemu
import protoemu_fw3     # what three_cores() and usb_enum(ep1=True) import
assert protoemu_fw3.SPI_LOOP_C2["core"] == 2 and len(bringup.fw.UART_TX["words"]) == 4
print("ok")
"""
MPY_HEAP = "192K"


def test_bundle_modules_import_under_micropython_with_a_small_heap(tmp_path):
    """MicroPython compiles bringup.py, protoemu_fw.py, protoemu.py and
    protoemu_fw3.py from source inside a 192 kB heap. Measured on the 64-bit
    Unix port, v1.22.1: these imports succeed from 160 kB up and fail at
    152 kB (before protoemu_fw3 and the new helpers: 152 kB and 144 kB). That
    bounds the compiler's need on a machine whose objects are twice the size
    of the RP2350's; it is not a measurement on the board or next to the SDK."""
    exe = os.environ.get("PE_MICROPYTHON") or os.path.expanduser("~/protoemu-flow/eth-tools/micropython")
    if not os.path.exists(exe) and shutil.which("micropython") is None:
        pytest.skip("no micropython: see docs/eth10-network.md")
    exe = exe if os.path.exists(exe) else shutil.which("micropython")
    (tmp_path / "t.py").write_text(MPY_SCRIPT)
    r = subprocess.run([exe, "-X", "heapsize=" + MPY_HEAP, str(tmp_path / "t.py")], capture_output=True, text=True,
                       timeout=60, env={**os.environ, "MICROPYPATH": str(MPY)})
    assert r.returncode == 0 and r.stdout.startswith("ok"), r.stdout + r.stderr
