"""Assemble the I²C controller presets for a 48 MHz project clock."""

import argparse
from pathlib import Path

from . import asm


SOURCE = Path(__file__).resolve().parents[2] / "firmware" / "i2c_master.pasm"

# Standard-mode uses 4+4 ticks. Fast-mode uses 5+4 and rounds the divider
# up to make even the shortest fractional-divider period 120 clocks.
PRESETS = {100: ("60", 0), 400: ("13.3359375", 1)}


def source_for(rate):
    """Return standalone assembler source for the specified bus rate in kHz."""
    try:
        divider, low_extra = PRESETS[rate]
    except KeyError:
        raise ValueError(f"I2C controller supports 100 or 400 kHz at 48 MHz, got {rate}") from None

    source = SOURCE.read_text()
    # The source timing annotations describe the Standard-mode default.
    lines = [line.partition(";")[0].rstrip() for line in source.splitlines()]
    if lines.count(".program i2c_master") != 1 or lines.count(".define LOW_EXTRA 0") != 1:
        raise ValueError("I2C controller preset directives changed")
    lines[lines.index(".define LOW_EXTRA 0")] = f".define LOW_EXTRA {low_extra}"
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
