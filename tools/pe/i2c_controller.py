"""Assemble the I²C controller presets for a 48 MHz project clock."""

import argparse
from pathlib import Path

from . import asm


SOURCE = Path(__file__).resolve().parents[2] / "firmware" / "i2c_master.pasm"

# rate (kHz) -> (CLKDIV, LOW_EXTRA, HIGH_EXTRA). Whole dividers, so every
# period is a fixed number of clocks. At 48 MHz, data bits are
# Standard-mode: 4 + 5 ticks of 60 clocks = 11.25 us (88.9 kHz), and
# Fast-mode: 6 + 4 ticks of 13 clocks = 2.708 us (369 kHz).
# test/model/test_i2c_presets.py checks the UM10204 minima and their margins.
PRESETS = {100: ("60", 0, 1), 400: ("13", 2, 0)}


def source_for(rate):
    """Return standalone assembler source for the specified bus rate in kHz."""
    try:
        divider, low_extra, high_extra = PRESETS[rate]
    except KeyError:
        raise ValueError(f"I2C controller supports 100 or 400 kHz at 48 MHz, got {rate}") from None

    source = SOURCE.read_text()
    # The source's defaults and timing annotations are the Standard-mode preset.
    lines = [line.partition(";")[0].rstrip() for line in source.splitlines()]
    defaults = (".define LOW_EXTRA 0", ".define HIGH_EXTRA 1")
    if lines.count(".program i2c_master") != 1 or any(lines.count(d) != 1 for d in defaults):
        raise ValueError("I2C controller preset directives changed")
    lines[lines.index(defaults[0])] = f".define LOW_EXTRA {low_extra}"
    lines[lines.index(defaults[1])] = f".define HIGH_EXTRA {high_extra}"
    lines.insert(lines.index(".program i2c_master") + 1, f".clkdiv {divider}")
    return f"; I2C controller for {rate} kHz at a 48 MHz project clock.\n" + "\n".join(lines).lstrip() + "\n"


def assemble(rate, *, sda=0, scl=1):
    """Return a program with its clock divider set. Configure pad ownership and open drain separately."""
    return asm.assemble(source_for(rate), {"SDA": sda, "SCL": scl})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rate", type=int, choices=PRESETS, required=True, help="bus clock in kHz")
    args = parser.parse_args()
    print(source_for(args.rate), end="")


if __name__ == "__main__":
    main()
