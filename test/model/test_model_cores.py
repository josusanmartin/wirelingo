"""fpga/kv260/host/model_cores.py: a board demo's --model path with the cycle model
at the KV260 builds' core count (bench plan G8). Each run is a subprocess, so the
patched defaults never leak into other tests."""
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
HOST = ROOT / "fpga/kv260/host"


def run(*argv, timeout=600):
    return subprocess.run([sys.executable, str(HOST / "model_cores.py"), *argv], capture_output=True, text=True,
                          timeout=timeout, cwd=ROOT)


def test_the_model_has_the_asked_core_count(tmp_path):
    probe = tmp_path / "probe_demo.py"
    probe.write_text("import sys\nfrom pe.modelhost import ModelHost\nfrom pe import sim\n"
                     "mh = ModelHost(); c = sim.Chip()\n"
                     "print(hex(mh.read(0x800)), mh.chip.ncores, mh.chip.nbanks, c.ncores, sys.argv[1:])\n")
    link = HOST / probe.name
    link.write_text(probe.read_text())
    try:
        for n, ident in (("3", "0x50453303"), ("2", "0x50452203")):
            r = run(n, probe.name, "--model", "x")
            assert r.returncode == 0, r.stderr
            assert f"ID {ident.upper().replace('0X', '0x')}" in r.stdout
            assert f"{ident} {n} {n} {n} ['--model', 'x']" in r.stdout, r.stdout
    finally:
        link.unlink()


def test_refuses_without_model_and_unknown_demos():
    assert run("3", "postfreeze_demo.py").returncode != 0
    assert run("3", "eth_tap.py", "--backend", "fpga", "--probe").returncode != 0
    assert run("5", "postfreeze_demo.py", "--model").returncode != 0
    r = run("3", "no_such_demo.py", "--model")
    assert r.returncode != 0 and "no no_such_demo.py" in r.stderr

