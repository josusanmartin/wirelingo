"""Draw the capture-to-replay workflow from the packaged functional record."""

import argparse
import json
from pathlib import Path


HERE = Path(__file__).resolve().parent
CAPTURE = HERE.parent / "i2c-autonomous" / "functional.json"
OUTPUT = HERE / "i2c-snapshot.svg"


def render(record):
    address = f'{record["address"]:02X}'
    rate_khz = 1_000_000_000 / record["minimum_timing_ps"]["period"]
    stages = (
        (32, "Core 0", "Capture SDA and SCL", f'{record["capture_records"]} timestamped FIFO records'),
        (424, "Loader", "Build a read-only image", f'{len(record["observed_registers"])} observed registers at 0x{address}'),
        (816, "Core 1", "Replay from SRAM", f'{rate_khz:g} kHz controller · SPI idle'),
    )
    parts = [
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1152 314" role="img" aria-labelledby="title desc">',
        '<title id="title">An I2C register capture becomes a standalone target</title>',
        '<desc id="desc">Core 0 captures FIFO records. The loader packs learned bytes into SRAM. '
        'Core 1 serves the same bytes while the SPI port stays idle. Two read results '
        'show the observed bytes, including a read that wraps from FF to 00.</desc>',
        '<style>text{font:16px system-ui,sans-serif;fill:#17323c}.title{font-size:29px;font-weight:750}'
        '.label{font-size:20px;font-weight:680}.muted{fill:#475e64}'
        '.hex{font:600 19px ui-monospace,monospace;fill:#165b63}</style>',
        '<defs><marker id="arrow" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" '
        'orient="auto"><path d="M0 0L10 5L0 10Z" fill="#55756c"/></marker></defs>',
        '<rect x="1" y="1" width="1150" height="312" rx="20" fill="#f8f7f1" stroke="#d3ddd6" stroke-width="2"/>',
        '<text x="32" y="48" class="title">An I2C register capture becomes a standalone target</text>',
        '<text x="32" y="76" class="muted">48 MHz packaged functional netlist · digital pin simulation</text>',
    ]
    for x, role, title, detail in stages:
        parts += [f'<rect x="{x}" y="100" width="304" height="102" rx="8" fill="#e5efea" stroke="#c9d8ce"/>',
                  f'<text x="{x+18}" y="126" class="muted">{role}</text>',
                  f'<text x="{x+18}" y="156" class="label">{title}</text>',
                  f'<text x="{x+18}" y="182" class="muted">{detail}</text>']
    for x in (350, 742):
        parts.append(f'<path d="M{x} 150h60" stroke="#55756c" stroke-width="2" marker-end="url(#arrow)"/>')
    for x, title, values in ((32, "Read at 0x12", record["replay_results"][1]),
                             (424, "Read at 0xFC across wrap", record["replay_results"][2]),
                             (816, "Read at an unseen register", record["replay_results"][3])):
        hexes = " ".join(f"{value:02X}" for value in values)
        parts += [f'<text x="{x}" y="247" class="muted">{title}</text>',
                  f'<text x="{x}" y="276" class="hex">{hexes}</text>']
    parts.append("</svg>")
    return "\n".join(parts) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=OUTPUT)
    args = parser.parse_args()
    args.output.write_text(render(json.loads(CAPTURE.read_text())))
