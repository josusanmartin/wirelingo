"""Replay compiler output through the frozen three-core SRAM RTL and SPI port.

After building bin/wlcc.exe in ocaml, run from the repository root with
    PYTHONPATH=tools python test/wld_pin_replay.py
Icarus Verilog and vvp are required. Add --raw-divider for the longer direct
divider test. This is a digital simulation with no physical timing annotation.
"""
import argparse
from dataclasses import dataclass
from pathlib import Path
import re
import subprocess
import tempfile

from pe import asm, host, sim
from pe.profile import PKG3


ROOT = Path(__file__).resolve().parents[1]
RTL = ("cg", "chip", "core", "fifo", "fifos", "hostport", "imem", "line")


@dataclass(frozen=True)
class Case:
    name: str
    body: str
    spans: tuple[int, ...]
    level: int = 0
    flip: int = 0
    config: str = "side_set 1 opt; side_pins uo0;"
    raw_divider: int | None = None
    output: str = "uo"
    init_r0: int | None = None


def cases(raw_divider):
    # Durations below are consecutive high, low, high, ... spans in input
    # clocks. No expected values come from the compiler or timing checker.
    yield Case("repeat-side", """
        loop {
          repeat 3 side 0 { drive side 1 for 12 cycles; }
          drive side 0 for 4 cycles;
        }
    """, (12, 1, 12, 1, 12, 6, 12))
    yield Case("compare", """
        reg x = 8192;
        loop {
          if (x == 8192) side 1 for 7 cycles { drive side 0 for 9 cycles; }
          else { drive side 0 for 5 cycles; }
        }
    """, (7, 9, 7, 9))
    for level in (0, 1):
        # Reverse the pin during the first hold to check when it was sampled.
        yield Case(f"sample-{level}", """
            loop {
              if (pin p0) side 1 for 129 cycles { drive side 0 for 7 cycles; }
              else { drive side 0 for 11 cycles; }
            }
        """, (129, 7, 129, 11) if level else (129, 11, 129, 7),
                   level, flip=16, config="side_set 1; side_pins uo0;")
        yield Case(f"counter-{level}", """
            loop {
              repeat 3 side 0 {
                if (pin p0) side 1 for 200 cycles { drive side 0 for 5 cycles; }
                else { drive side 0 for 5 cycles; }
              }
              drive side 0 for 24 cycles;
            }
        """, (200, 5, 200, 5, 200, 30, 200), level)
    yield Case("fractional", """
        loop {
          if (pin p0) side 1 for 130 cycles { drive side 0 for 6 cycles; }
          else { drive side 0 for 8 cycles; }
        }
    """, (195, 12, 195, 12), config="side_set 1; side_pins uo0; clkdiv 1.5;")
    yield Case("declaration", """
        loop {
          if (pin p0) side 1 for 129 cycles { drive side 0 for 5 cycles; reg y; }
          else { drive side 1 for 6 cycles; drive side 0 for 7 cycles; }
        }
    """, (129, 5, 129, 5), level=1)
    for name, tail in (("while", "while (pin p0)"), ("repeat", "repeat x")):
        yield Case(f"wrap-{name}", f"""
            reg x = 0;
            loop {{
              drive side 1 for 4 cycles;
              drive side 0 for 6 cycles;
              {tail} side 0 {{ drive side 0 for 3 cycles; }}
            }}
        """, (4, 7, 4, 7, 4))
    yield Case("wrap-empty", """
        loop {
          drive side 1 for 4 cycles;
          if (pin p0) side 0 for 6 cycles { drive side 0 for 3 cycles; }
          else { }
        }
    """, (4, 6, 4, 6, 4))
    yield Case("nested-loop", """
        if (pin p0) side 0 {
          loop { drive side 1 for 5 cycles; drive side 0 for 5 cycles; }
        }
        drive side 1 for 4 cycles;
        drive side 0 for 6 cycles;
    """, (4, 7, 4, 7, 4))
    for option in ("opt", ""):
        yield Case("uio-" + (option or "mandatory"), """
            loop {
              drive uio0 = 1 for 7 cycles;
              drive uio0 = 0 for 5 cycles;
              drive uio0 = hiz side 0 for 3 cycles;
            }
        """, (7, 5, 3, 7, 5, 3), config=f"side_set 1 {option}; side_pins uio0;",
                   output="uio")
    yield Case("virtual-oe", "drive v2 = 1; halt;", (),
               config="side_set 1 opt; side_pins v2;", output="virtual")
    for level in (0, 1):
        yield Case(f"live-arm-{level}", """
            reg x = 0;
            if (pin p0) {
              loop { x = 1; drive side 1 for 3 cycles; drive side 0 for 5 cycles; }
            }
            if (x) { drive side 1 for 8 cycles; }
            else { drive side 1 for 4 cycles; }
            drive side 0 for 3 cycles;
        """, (3, 6, 3, 6) if level else (4, 6, 4, 6), level)
    group = (3, 3, 3, 3, 3, 14)
    yield Case("count-live", """
        reg x = 3;
        loop {
          repeat x side 0 { drive side 1 for 3 cycles; drive side 0 for 2 cycles; }
          drive side 0 for 8 cycles;
        }
    """, group + group + (3,))
    yield Case("count-read", """
        reg x = 3;
        repeat x side 0 {
          if (x == 3) side 1 for 2 cycles { drive side 0 for 3 cycles; }
          else { drive side 0 for 7 cycles; }
        }
        drive side 1 for 5 cycles;
        drive side 0;
        halt;
    """, (2, 4, 2, 4, 2, 4, 5))
    yield Case("count-write", """
        reg x = 3;
        repeat x side 0 { drive side 1 for 3 cycles; x = 1 side 0; }
        if (x == 1) side 0 { drive side 1 for 5 cycles; }
        else { drive side 1 for 7 cycles; }
        drive side 0;
        halt;
    """, (3, 2, 3, 2, 3, 4, 5))
    yield Case("count-nested", """
        reg x = 2;
        repeat x side 0 {
          repeat x side 0 { drive side 1 for 3 cycles; drive side 0 for 2 cycles; }
          drive side 0 for 8 cycles;
        }
        drive side 1 for 7 cycles;
        drive side 0;
        halt;
    """, (3, 3, 3, 15, 3, 3, 3, 12, 7))
    yield Case("count-preload", """
        reg x @ r0;
        repeat x side 0 { drive side 1 for 3 cycles; }
        drive side 0 for 7 cycles;
    """, (3, 1, 3, 11, 3, 1, 3, 11, 3), init_r0=2)
    yield Case("count-dead", """
        reg x = 3;
        repeat x side 0 { drive side 1 for 3 cycles; drive side 0 for 2 cycles; }
        drive side 1 for 7 cycles;
        drive side 0;
        halt;
    """, (3, 3, 3, 3, 3, 3, 7))
    if raw_divider:
        # Raw INT=0 and FRAC=128 is deliberately outside the WLD clock API.
        yield Case("raw-divider", """
            loop { drive side 1 for 1 cycles; drive side 0 for 1 cycles; }
        """, (65536, 1, 65536, 1), raw_divider=128)


def build_rtl(work):
    # Use the shipped wrapper without duplicating its generated module name.
    top = re.search(r"^module\s+(\w+)\s*\(", (ROOT / "src/project.v").read_text(), re.M)
    if not top:
        raise ValueError("cannot identify the project wrapper")
    subprocess.run([
        "iverilog", "-g2012", "-s", "wld_pins_tb", f"-DWLD_DUT={top[1]}",
        "-o", work / "pins.vvp", "test/wld_pins_tb.sv", "test/sram_model.v",
        "src/project.v", *(f"src/pe_{name}.sv" for name in RTL),
    ], cwd=ROOT, check=True)


def replay(case, work, wlcc):
    source = f"protocol replay {{ clk 50 MHz; {case.config} }}\n"
    (work / "case.wld").write_text(source + case.body)
    try:
        pasm = subprocess.check_output(
            [wlcc, "compile", "case.wld"], cwd=work, text=True, timeout=15,
        )
    except subprocess.TimeoutExpired as exc:
        raise ValueError("compiler timed out") from exc
    writes = host.pin_owner_writes({8: 0}, profile=PKG3)
    writes += host.load_program(0, asm.assemble(pasm), profile=PKG3)
    if case.raw_divider is not None:
        writes.append((sim.core_reg(0, sim.C_CLKDIV), case.raw_divider))
    if case.init_r0 is not None:
        writes.append((sim.core_reg(0, sim.C_R0), case.init_r0))
    writes += host.start_writes(1)
    (work / "frames.hex").write_text("".join(
        f"02{address:04x}{value:08x}\n" for address, value in writes
    ))
    result = subprocess.check_output([
        "vvp", "pins.vvp", f"+n={len(writes)}", f"+level={case.level}",
        f"+flip={case.flip}", f"+samples={sum(case.spans) + 64}",
        *{"uo": [], "uio": ["+uio"], "virtual": ["+readback"]}[case.output],
    ], cwd=work, text=True)
    if "complete" not in result.splitlines():
        raise ValueError("replay did not complete")
    if case.output == "virtual":
        values = re.search(r"^registers (\w+) (\w+) (\w+)$", result, re.M)
        if not values or any(int(v, 16) != 1 << 26 for v in values.groups()):
            raise ValueError(f"expected V2 high in PINS/OUT/OE, got {values and values.groups()}")
        print(f"PASS {case.name}  V2 high in SPI reads of PINS, PIN_OUT and PIN_OE")
        return
    events = re.findall(r"^edge (\d+) (\d+)$", result, re.M)[:len(case.spans) + 1]
    edges = [int(t) for t, _ in events]
    levels = [int(v) for _, v in events]
    # Check actual pad drive as well as timing. UIO0 carries {OE, data}.
    states = (3, 2, 0) if case.output == "uio" else (1, 0)
    expected = [states[i % len(states)] for i in range(len(case.spans) + 1)]
    got = tuple(b - a for a, b in zip(edges, edges[1:]))
    if got != case.spans or levels != expected:
        raise ValueError(f"expected {case.spans} {expected}, measured {got} {levels}")
    print(f"PASS {case.name}  {case.output.upper()}0 clocks {got}, levels {levels}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--wlcc", type=Path, default=ROOT / "ocaml/_build/default/bin/wlcc.exe")
    parser.add_argument("--raw-divider", action="store_true")
    args = parser.parse_args()
    failed = 0
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        build_rtl(work)
        for case in cases(args.raw_divider):
            try:
                replay(case, work, args.wlcc.resolve())
            except (ValueError, subprocess.CalledProcessError) as exc:
                print(f"FAIL {case.name}  {exc}")
                failed += 1
    return int(failed != 0)


if __name__ == "__main__":
    raise SystemExit(main())
