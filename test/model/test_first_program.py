"""docs/first-program.md cannot rot: the program on the page is saved as the
page says, every `$ command` shown there is run as written and its output
compared line for line with the page, the VCD is read back, the sentence about
a failing deadline is tried, and the board steps (`>>>` lines) are executed
against the stand-in SDK with the cycle model behind it. Evidence level: model."""
import os
import pathlib
import shlex
import subprocess
import sys

import pytest

from pe import run
from pe.modelhost import ModelHost
from test_geometry_from_id import board  # noqa: F401  (the fake ttboard SDK fixture)

ROOT = pathlib.Path(__file__).resolve().parents[2]
PAGE = ROOT / "docs" / "first-program.md"
MODULES = ("pe.run", "pe.timing", "pe.export")


def blocks():
    """The page's fenced blocks, each a list of lines."""
    out, cur = [], None
    for line in PAGE.read_text().split("\n"):
        if line.startswith("```"):
            if cur is None:
                cur = []
            else:
                out.append(cur)
                cur = None
        elif cur is not None:
            cur.append(line)
    assert cur is None
    return out


def source():
    (src,) = [b for b in blocks() if b[0].startswith("; hello.pasm")]
    return "\n".join(src) + "\n"


def commands():
    """{module: (argv after the module, the output shown)} for each `$` block."""
    out = {}
    for b in blocks():
        if b[0].startswith("$ "):
            words = shlex.split(b[0][2:])
            assert words[:3] == ["PYTHONPATH=tools", "python", "-m"] and words[3] in MODULES, b[0]
            assert words[3] not in out
            out[words[3]] = (words[4:], "\n".join(b[1:]) + "\n")
    return out


def shell(tmp_path, module, argv):
    """Run `python -m module argv` in tmp_path, as the page's command line does from the repository root."""
    env = dict(os.environ, PYTHONPATH=str(ROOT / "tools"), PYTHONDONTWRITEBYTECODE="1")
    return subprocess.run([sys.executable, "-m", module, *argv], cwd=tmp_path, env=env, capture_output=True, text=True)


@pytest.fixture
def saved(tmp_path):
    (tmp_path / "hello.pasm").write_text(source())
    return tmp_path


def test_page_shows_all_three_tools():
    assert set(commands()) == set(MODULES)
    assert len(source().splitlines()) <= 20                  # one screen: about ten instructions and directives


@pytest.mark.parametrize("module", MODULES)
def test_command_output_is_the_page(saved, module):
    argv, shown = commands()[module]
    r = shell(saved, module, argv)
    assert (r.returncode, r.stderr) == (0, "")
    assert r.stdout == shown


def test_vcd_holds_the_same_bytes(saved):
    argv, _ = commands()["pe.run"]
    assert shell(saved, "pe.run", argv).returncode == 0
    lines = (saved / "hello.vcd").read_text().split("\n")
    assert lines[0] == "$timescale 1ns $end" and "$var wire 1 ! uo0 $end" in lines
    changes, t = [], 0
    for line in lines[lines.index("$enddefinitions $end") + 1:]:
        if line.startswith("#"):
            t = int(line[1:])
        elif line:
            assert line[1:] == "!"
            changes.append((t, int(line[0])))
    assert t == 1_000_000                                    # 48000 clocks at 48 MHz, in ns
    got = run.uart_bytes(changes, 1e9 / 115200, t)
    assert bytes(b for _, b, _ in got) == b"Hi" * 5 and all(stop for _, _, stop in got)


def test_shorter_bit_fails_the_deadline(saved):
    text = source()
    assert text.count("[6]") == 1
    (saved / "hello.pasm").write_text(text.replace("[6]", "[5]"))
    r = shell(saved, "pe.timing", commands()["pe.timing"][0])
    assert r.returncode == 1 and "->  FAIL" in r.stdout and "PASS" not in r.stdout


def test_board_steps_send_hi(saved, board, monkeypatch):  # noqa: F811
    """The `>>>` lines as typed, on the fake SDK: the exported snippet loads
    core 0 of a 3-core chip through the driver and uo0 carries "Hi"."""
    (repl,) = [b for b in blocks() if b[0].startswith(">>> ")]
    assert all(line.startswith(">>> ") for line in repl)
    (saved / "hello_fw.py").write_text(commands()["pe.export"][1])
    monkeypatch.chdir(saved)
    mh = ModelHost(ncores=3, nbanks=3)
    board(mh)                                                # the fake SDK's board now has this chip
    edges = run.record(mh)
    ns = {}
    for line in repl:
        exec(line[4:], ns)
    assert (ns["pe"].ncores, ns["pe"].nbanks) == (3, 3)
    mh.step(30000)
    got = run.uart_bytes(edges[8], 48e6 / 115200, mh.chip.cycle)
    assert bytes(b for _, b, _ in got)[:6] == b"HiHiHi" and all(stop for _, _, stop in got)
    assert not mh.chip.cores[0].fault
