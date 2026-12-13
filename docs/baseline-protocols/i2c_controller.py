"""Generate a 48 MHz I2C controller firmware variant and check pin timings."""

import argparse
from pathlib import Path
import sys


# NXP UM10204 rev. 7, Table 11. Minima in ps, plus the period implied by fSCL.
MINIMUM_PS = {
    100: {
        "period": 10_000_000, "tLOW": 4_700_000, "tHIGH": 4_000_000,
        "tHD;STA": 4_000_000, "tSU;STA": 4_700_000, "tSU;STO": 4_000_000,
        "tBUF": 4_700_000, "tSU;DAT": 250_000,
    },
    400: {
        "period": 2_500_000, "tLOW": 1_300_000, "tHIGH": 600_000,
        "tHD;STA": 600_000, "tSU;STA": 600_000, "tSU;STO": 600_000,
        "tBUF": 1_300_000, "tSU;DAT": 100_000,
    },
}


def tuned_source(rate):
    # The pin decoder also runs in replays whose pinned source predates presets.
    from pe.i2c_controller import source_for

    return source_for(rate)


def pin_timings(edges):
    """Measure settled SDA/SCL events with SDA at bit 0 and SCL at bit 1.

    An SCL high interval framing a START or STOP is counted separately from
    data and ACK clocks. The capture starts and ends at idle (both lines high).
    """
    values = {name: [] for name in MINIMUM_PS[100]}
    previous = 3
    busy = False
    start = stop = fall = rise = sda_change = None
    for tick, bus in edges:
        sda, scl = bus & 1, bus & 2
        changed = bus ^ previous
        if changed & 1:
            sda_change = tick
            if scl and previous & 2:
                if not sda:
                    if busy:
                        assert rise is not None
                        values["tSU;STA"].append(tick - rise)
                    elif stop is not None:
                        values["tBUF"].append(tick - stop)
                    busy = True
                    start = tick
                else:
                    assert busy and rise is not None
                    values["tSU;STO"].append(tick - rise)
                    busy = False
                    stop = tick
        if changed & 2:
            assert busy, "SCL toggled outside a transaction"
            if scl:
                assert fall is not None and sda_change is not None
                values["tLOW"].append(tick - fall)
                rise = tick
                setup = tick - sda_change
            else:
                if start is not None:
                    values["tHD;STA"].append(tick - start)
                    start = None
                else:
                    assert rise is not None
                    values["tHIGH"].append(tick - rise)
                    values["period"].append(tick - fall)
                    values["tSU;DAT"].append(setup)
                fall = tick
        previous = bus
    assert not busy and previous == 3, "transaction ended without an idle bus"
    return values


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rate", type=int, choices=MINIMUM_PS, required=True, help="bus clock in kHz")
    args = parser.parse_args()
    sys.stdout.write(tuned_source(args.rate))


if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools"))
    main()
