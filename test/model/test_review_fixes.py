"""Regression tests for review fixes: lazy Core._src ticks:read coverage and
usb_demo.py --model honoring --speed and --firmware (Astra A8)."""
import ast
import argparse
import builtins
import pathlib
import sys
from types import SimpleNamespace

from pe import asm, host, sim
from pe.modelhost import ModelHost

ROOT = pathlib.Path(__file__).resolve().parents[2]


def test_core_src_ticks_read_coverage_is_not_vacuous():
    """Reading non-TICKS sources (PINS, ISR, STATUS, PC, LR) must not fire
    cover('ticks:read'); reading TICKS must fire it."""
    mh = ModelHost(ncores=3, nbanks=3)
    prog = asm.assemble("""
.program no_ticks
    mov r0, pins
    mov r1, isr
    mov r2, status
    mov r3, pc
    mov r0, lr
    halt
""")
    mh.apply(host.load_program(0, prog, 0, clkdiv=1 << 8))
    mh.start(1)
    mh.step(20)
    assert mh.chip.cores[0].halted
    assert "ticks:read" not in mh.chip.stats

    mh2 = ModelHost(ncores=3, nbanks=3)
    prog2 = asm.assemble("""
.program reads_ticks
    mov r0, ticks
    halt
""")
    mh2.apply(host.load_program(0, prog2, 0, clkdiv=1 << 8))
    mh2.start(1)
    mh2.step(20)
    assert mh2.chip.cores[0].halted
    assert mh2.chip.stats.get("ticks:read", 0) == 1


def test_usb_demo_model_dispatch_honors_speed_and_firmware(monkeypatch):
    """Astra A8: usb_demo.py --model passes requested --speed and --firmware to
    run_model without importing board hardware modules."""
    path = ROOT / "fpga/kv260/host/usb_demo.py"
    tree = ast.parse(path.read_text())
    node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "main")
    calls = []

    def fake_run_model(*args, **kwargs):
        calls.append((args, kwargs))
        return (SimpleNamespace(log=[], turnarounds=[2.0]),
                dict(address=7, configured=True, pending_address=False, stalled=False),
                100)

    def deny_import(*args, **kwargs):
        raise AssertionError("usb_demo --model must not import hardware modules")

    ns = dict(argparse=argparse, sys=sys, __doc__="test",
              FIRMWARE={"ep1": None, "usb_enum": None}, run_model=fake_run_model,
              __builtins__=dict(vars(builtins), __import__=deny_import))
    exec(compile(ast.Module(body=[node], type_ignores=[]), path.name, "exec"), ns)

    monkeypatch.setattr(sys, "argv", ["usb_demo.py", "--model", "--firmware", "ep1", "--speed", "full"])
    ns["main"]()
    assert calls and all(kw.get("speed") == "full" and kw.get("firmware") == "ep1" for _, kw in calls)
    assert [args[0] for args, _ in calls] == [0, 2500, -2500]
