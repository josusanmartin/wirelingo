"""Model wrapper geometry, allowed dispatch and hardware refusals."""
import os
import pathlib
import sys

import pytest


HOST = pathlib.Path(__file__).resolve().parents[2] / "fpga/kv260/host"


@pytest.fixture
def wrapper(monkeypatch):
    monkeypatch.syspath_prepend(str(HOST))
    import model_cores
    from pe import modelhost, sim

    # These changes belong to the wrapper process. Restore them in pytest.
    for cls in (modelhost.ModelHost, sim.Chip):
        monkeypatch.setattr(cls.__init__, "__defaults__", cls.__init__.__defaults__)
    monkeypatch.setattr(sys, "argv", sys.argv)
    return model_cores


@pytest.mark.parametrize("n, ident", [("3", 0x50453303), ("2", 0x50452203)])
def test_model_defaults_for_allowed_demo(wrapper, monkeypatch, n, ident):
    from pe import modelhost, sim

    calls = []

    def dispatch(path, *, run_name):
        mh, chip = modelhost.ModelHost(), sim.Chip()
        assert mh.read(0x800) == ident
        assert mh.chip.ncores == mh.chip.nbanks == chip.ncores == chip.nbanks == int(n)
        assert run_name == "__main__"
        calls.append((pathlib.Path(path).name, sys.argv[1:]))

    monkeypatch.setattr(wrapper.runpy, "run_path", dispatch)
    wrapper.main([n, "postfreeze_demo.py", "--model", "uart"])
    assert calls == [("postfreeze_demo.py", ["--model", "uart"])]


@pytest.mark.parametrize("args", [
    ["3", "postfreeze_demo.py"],
    ["3", "postfreeze_demo.py", "--model", "--model"],
    ["3", "postfreeze_demo.py", "--save=--model"],
    ["3", "usb_replay_demo.py", "--model", "--expect", "revision"],
    ["3", "eth_tap.py", "--backend", "fpga", "--probe"],
    ["3", "eth_tap.py", "--model", "--backend", "fpga", "--probe"],
    ["3", "eth_tap.py", "--backend", "fpga", "--model", "--probe"],
    ["3", "eth_tap.py", "--backend", "fpga-model", "--backend=fpga", "--probe"],
    ["3", "eth_tap.py", "--backend=fpga", "--backend", "fpga-model", "--probe"],
    ["3", "eth_tap.py", "--backend", "fpga-model", "--backend", "fpga-model", "--probe"],
    ["3", "eth_tap.py", "--backend", "fpga-model", "--measure-spim", "--probe"],
    ["3", "eth_tap.py", "--backend", "fpga-model", "--measure", "--probe"],
    ["3", "eth_tap.py", "--backend", "fpga-model"],
    ["3", "pmod_state.py", "--model"],
    ["3", "no_such_demo.py", "--model"],
    ["5", "postfreeze_demo.py", "--model"],
])
def test_refuses_before_dispatch(wrapper, monkeypatch, args):
    def deny_dispatch(*args, **kwargs):
        pytest.fail("refused invocation reached demo dispatch")

    monkeypatch.setattr(wrapper.runpy, "run_path", deny_dispatch)
    with pytest.raises(SystemExit) as exc:
        wrapper.main(args)
    assert exc.value.code != 0


def test_ethernet_probe_runs_without_hardware(wrapper, monkeypatch, capsys):
    import fabric_guard

    original_open = os.open

    def guarded_open(path, *args, **kwargs):
        if os.fsdecode(path) == "/dev/mem":
            pytest.fail("model probe tried to open hardware memory")
        return original_open(path, *args, **kwargs)

    def deny_board(*args, **kwargs):
        pytest.fail("model probe consulted the hardware guard")

    monkeypatch.setattr(os, "open", guarded_open)
    monkeypatch.setattr(fabric_guard, "require_app", deny_board)
    with pytest.raises(SystemExit) as exc:
        wrapper.main(["3", "eth_tap.py", "--backend", "fpga-model", "--probe"])
    assert exc.value.code == 0
    assert "probe PASS" in capsys.readouterr().out
