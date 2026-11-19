"""Assemble the I2C controller presets for a 48 MHz project clock: Standard-mode
(--rate 100, SCL 87.43 kHz) and Fast-mode (--rate 400, SCL 355.56 kHz)."""

import argparse
from pathlib import Path

from . import asm


SOURCE = Path(__file__).resolve().parents[2] / "firmware" / "i2c_master.pasm"

# rate (kHz) -> (CLKDIV, LOW_EXTRA, HIGH_EXTRA). Whole dividers, so every
# period is a fixed number of clocks. At 48 MHz, data bits are
# Standard-mode: 4 + 5 ticks of 61 clocks = 11.4375 us (87.43 kHz), and
# Fast-mode: 5 + 4 ticks of 15 clocks = 2.8125 us (355.56 kHz).
# Each divider is the smallest whole one for which every high-phase interval
# after a stretched clock beats its UM10204 minimum plus the mode's largest
# rise time by at least 50 ns, with one clock taken off for a target that
# releases SCL just before the synchroniser's capturing edge.
# test/model/test_i2c_presets.py checks the UM10204 minima and their margins.
PRESETS = {100: ("61", 0, 1), 400: ("15", 1, 0)}
NAMES = {100: "Standard-mode", 400: "Fast-mode"}
F_PROJECT = 48_000_000


def ticks_per_bit(rate):
    """Ticks per data bit: 4 + LOW_EXTRA low and 4 + HIGH_EXTRA high."""
    _, low_extra, high_extra = PRESETS[rate]
    return 8 + low_extra + high_extra


def tick_hz(rate):
    """The preset's tick rate. At another project clock, load
    host.clkdiv_for(f_clk, tick_hz(rate)) to keep the same SCL timing."""
    return F_PROJECT / int(PRESETS[rate][0])


def scl_hz(rate):
    """SCL rate of data bits with ideal edges."""
    return tick_hz(rate) / ticks_per_bit(rate)


SCL_HZ = {rate: scl_hz(rate) for rate in PRESETS}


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
    head = (f"; I2C controller, {NAMES[rate]} preset: SCL {SCL_HZ[rate] / 1000:.2f} kHz "
            f"at a 48 MHz project clock.\n")
    return head + "\n".join(lines).lstrip() + "\n"


def assemble(rate, *, sda=0, scl=1):
    """Return a program with its clock divider set. Configure pad ownership and open drain separately."""
    return asm.assemble(source_for(rate), {"SDA": sda, "SCL": scl})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rate", type=int, choices=PRESETS, required=True,
                        help="100: Standard-mode (SCL 87.43 kHz); 400: Fast-mode (SCL 355.56 kHz)")
    args = parser.parse_args()
    print(source_for(args.rate), end="")


if __name__ == "__main__":
    main()
