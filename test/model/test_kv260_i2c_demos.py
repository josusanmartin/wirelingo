"""The KV260 host demos' I2C runs on the cycle model (no board): they load the
pe.i2c_controller presets with the preset's tick at the board's 50 MHz, print
the SCL rate they run, and pass. v2_demo.demo_i2c runs against fabric_ping's
fake board; legacy_demo.i2c_sniff_live predicts its EEPROM's answers on the
model for the current image, then replays them, as on the board. Neither has
been rerun on the KV260 since the presets changed."""
import contextlib
import io
import pathlib
import sys

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]
HOST = ROOT / "fpga/kv260/host"
sys.path.insert(0, str(HOST))
sys.path.insert(0, str(ROOT / "tools"))
import legacy_demo                               # noqa: E402
import v2_demo                                   # noqa: E402
from pe import host, i2c_controller              # noqa: E402
from test_fabric_ping import fake_board          # noqa: E402
from test_i2c_presets import COMMANDS, REPLIES, TIMING, run   # noqa: E402

F_BOARD = 50e6


@pytest.mark.parametrize("rate", [100, 400])
def test_preset_tick_at_the_board_clock_keeps_the_rate(rate):
    """At 50 MHz, the divider for the preset's tick gives the preset's SCL rate."""
    prog = i2c_controller.assemble(rate)
    div = host.clkdiv_for(F_BOARD, i2c_controller.tick_hz(rate))
    prog.config["clkdiv"] = (div >> 8, div & 0xFF)
    edges, replies, f1 = run(prog, COMMANDS)
    assert replies == REPLIES and not f1
    shortest = min(TIMING.pin_timings(edges)["period"])            # a data bit, in 50 MHz clocks
    assert abs(shortest - F_BOARD / i2c_controller.scl_hz(rate)) <= 1   # the fractional divider: +-1 clock


@pytest.mark.parametrize("rate", [100, 400])
def test_v2_demo_i2c_runs_the_preset_and_says_its_rate(rate):
    rig, _ = fake_board()
    rig.hw.timeout = 300            # demo_i2c's wall-clock progress guard: the model runs slower under load
    loads, load = [], rig.hw.load
    rig.hw.load = lambda core, prog, **cfg: (loads.append((core, prog.words, cfg["clkdiv"])), load(core, prog, **cfg))
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        v2_demo.demo_i2c(rig.hw, rate)
    div = host.clkdiv_for(F_BOARD, i2c_controller.tick_hz(rate))
    assert loads == [(0, i2c_controller.assemble(rate).words, div)]
    name, khz = i2c_controller.NAMES[rate], i2c_controller.scl_hz(rate) / 1e3
    assert f"{name} preset, SCL {khz:.2f} kHz" in out.getvalue()
    assert "same answers as an EEPROM" in out.getvalue()


def test_legacy_sniffer_demo_passes_on_the_model():
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        results = legacy_demo.run_all(legacy_demo.ModelRig(), ["i2c_sniff_live"], None)
    assert results == [("i2c_sniff_live", "i2c_sniff_live", "PASS")], out.getvalue()
    assert f"SCL {i2c_controller.scl_hz(100) / 1e3:.2f} kHz" in out.getvalue()
