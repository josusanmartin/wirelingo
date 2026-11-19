"""Draw the live-reload timeline from the captured pin edges."""

import argparse
import json
from pathlib import Path


HERE = Path(__file__).resolve().parent
CAPTURE = HERE.parent / "sent-fast" / "live-reload-gates.json"
DELAYED = HERE.parent / "sent-fast" / "live-reload-slow.json"
FIGURE = HERE / "live-reload.svg"
PS_PER_MS = 10**9


def relative(trace):
    return [(time - trace[0][0], level) for time, level in trace]


def max_error(observed, expected):
    if not observed or len(observed) != len(expected):
        raise ValueError("unexpected edge count")
    if any(level != want for (_, level), (_, want) in zip(observed, expected)):
        raise ValueError("unexpected edge polarity")
    return max(abs(time - want) for (time, _), (want, _) in zip(relative(observed), expected))


def uart_schedule(record):
    payload = bytes.fromhex(record["uart_bytes"])
    bit_ps = record["uart_bit_clocks"] * record["clock_ps"]
    bits = [level for byte in payload for level in (0, *(byte >> i & 1 for i in range(8)), 1)]
    return [(i * bit_ps, level) for i, (prior, level) in enumerate(zip([1, *bits], bits)) if prior != level]


def validate(record):
    uart = record["uart"]
    reference = record["scl_reference"]
    scl = record["scl"]
    loads = record["loads"]
    if not reference or len(scl) != 2 or [load["target"] for load in loads] != ["SENT", "UART"]:
        raise ValueError("missing control trace or reload window")
    uart_error = max_error(uart, uart_schedule(record))
    scl_errors = [max_error(trace, relative(reference)) for trace in scl]
    timing = record.get("timing", {"limit_ps": 0, "uart_error_ps": 0, "scl_error_ps": [0, 0]})
    limit = timing["limit_ps"]
    if (limit not in (0, (record["clock_ps"] - 1) // 2)
            or timing["uart_error_ps"] != uart_error or timing["scl_error_ps"] != scl_errors
            or max(uart_error, *scl_errors) > limit):
        raise ValueError("recorded edge timings disagree with the timing checks")
    for load, trace in zip(loads, scl):
        start, end = load["start_ps"], load["end_ps"]
        if not (trace[0][0] < start < end < trace[-1][0] and uart[0][0] < start < end < uart[-1][0]):
            raise ValueError("SRAM write is outside the observed traffic")
        for field, edges in (("uart_edges", uart), ("scl_edges", trace)):
            if load[field] != sum(start < time < end for time, _ in edges):
                raise ValueError(f"inconsistent {field} inside {load['target']} write")
    return timing


def delayed_panel(timing):
    limit = timing["limit_ps"]
    labels = ("UART TX", "I2C SCL · SENT write", "I2C SCL · UART write")
    errors = (timing["uart_error_ps"], *timing["scl_error_ps"])
    parts = [
        '<path d="M43 444H1117" stroke="#d5d9d1"/>',
        '<text x="43" y="474" class="label">Delay-annotated cadence</text>',
        f'<text x="1117" y="474" text-anchor="end" class="muted">Limit {limit / 1000:.3f} ns per edge</text>',
    ]
    for label, error, y in zip(labels, errors, (512, 546, 580)):
        dot = 312 + 624 * error / limit
        parts.extend([
            f'<text x="43" y="{y + 5}">{label}</text>',
            f'<path d="M312 {y}H936" stroke="#d5d9d1" stroke-width="2"/>',
            f'<circle cx="{dot:.2f}" cy="{y}" r="5" fill="#166b73"/>',
            f'<text x="1117" y="{y + 5}" text-anchor="end" class="muted">{error / 1000:.3f} ns max</text>',
        ])
    return parts


def render(record, delayed=None):
    timing = validate(record)
    if delayed is not None:
        timing = validate(delayed)
        if not timing["limit_ps"] or any(delayed[key] != record[key] for key in ("uart_bytes", "i2c", "core2")):
            raise ValueError("the delayed capture must contain the same transactions")
    uart, scl, loads = record["uart"], record["scl"], record["loads"]
    bit_ps = record["uart_bit_clocks"] * record["clock_ps"]
    frame_bits = 10 * len(bytes.fromhex(record["uart_bytes"]))
    origin = min(uart[0][0], scl[0][0][0])
    end = max(uart[0][0] + frame_bits * bit_ps, scl[-1][-1][0])
    left, right = 227, 1117
    height = 612 if timing["limit_ps"] else 439

    def x(tick):
        return left + (right - left) * (tick - origin) / (end - origin)

    def waveform(edges, high, low, css):
        path = f"M{left} {high} " + " ".join(
            f"H{x(time):.2f}V{high if level else low}" for time, level in edges
        )
        return f'<path d="{path} H{right}" class="{css}"/>'

    parts = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1160 {height}" role="img" aria-labelledby="title desc">',
        '<title id="title">UART and I2C continue through two writes to core 2’s instruction bank</title>',
        '<desc id="desc">The UART and I2C clock waveforms come from simulation. '
        'Both lines transition during each highlighted SRAM write. The I2C edge cadence matches '
        'a control exchange with no reload.</desc>',
        '<style>text{font:16px system-ui,sans-serif;fill:#172e36}'
        '.title{font-size:29px;font-weight:750}.label{font-size:17px;font-weight:670}'
        '.muted{fill:#475d63}.ticks{font-size:14px;fill:#475d63}'
        '.uart,.scl{fill:none;stroke-width:1.8}.uart{stroke:#166b73}.scl{stroke:#4c467d}</style>',
        f'<rect x="1" y="1" width="1158" height="{height - 2}" rx="22" fill="#f8f7f2" stroke="#d5d9d1" stroke-width="2"/>',
        '<text x="43" y="48" class="title">Reload core 2 while UART and I2C stay live</text>',
        f'<text x="43" y="81" class="muted">8×4 simulated pin edges · {record["clock_ps"] / 1000:.3f} ns project clock</text>',
    ]
    for load, fill in zip(loads, ("#f4d2bc", "#dce8ce")):
        x0, x1 = x(load["start_ps"]), x(load["end_ps"])
        parts.append(f'<rect x="{x0:.2f}" y="117" width="{x1 - x0:.2f}" height="144" rx="4" fill="{fill}"/>')
    for delta in range(0, end - origin + 1, PS_PER_MS // 2):
        xpos = x(origin + delta)
        parts.append(f'<path d="M{xpos:.2f} 117V269" stroke="#aebeba" stroke-width="1" opacity=".64"/>')
        label = "0" if not delta else f"{delta / PS_PER_MS:.1f}"
        parts.append(f'<text x="{xpos:.2f}" y="290" class="ticks" text-anchor="middle">{label} ms</text>')
    parts.extend([
        '<text x="43" y="146" class="label">Core 0 · UART TX</text>',
        f'<text x="43" y="174" class="muted">uo[0] · {frame_bits // 10} bytes</text>',
        '<text x="43" y="223" class="label">Core 1 · I2C SCL</text>',
        '<text x="43" y="250" class="muted">uio[1] · two reads</text>',
        waveform(uart, 133, 171, "uart"),
        waveform([edge for exchange in scl for edge in exchange], 212, 250, "scl"),
    ])
    for load, card_x, label, fill in zip(
        loads, (43, 588), ("Load SENT into core 2", "Restore UART on core 2"), ("#f4d2bc", "#dce8ce")
    ):
        duration = (load["end_ps"] - load["start_ps"]) / 10**6
        parts.extend([
            f'<rect x="{card_x}" y="314" width="529" height="77" rx="10" fill="{fill}"/>',
            f'<text x="{card_x + 16}" y="340" class="label">{label}</text>',
            f'<text x="{card_x + 16}" y="368" class="muted">{load["words"]} words · {duration:.3f} µs · '
            f'{load["uart_edges"]} UART edges · {load["scl_edges"]} SCL edges</text>',
        ])
    decoded = int(record["core2"][1], 16)
    parts.append(f'<text x="43" y="419" class="muted">Core 2 received U → 0x{decoded:08X} in SENT → R on ui[0]. '
                 'Each I2C exchange matched the control’s SCL timing.</text>')
    if timing["limit_ps"]:
        parts.extend(delayed_panel(timing))
    return "\n".join([*parts, "</svg>"]) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", nargs="?", type=Path)
    parser.add_argument("--delayed", type=Path, help="delay-annotated capture paired with the timeline")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    source = args.capture or CAPTURE
    delayed = args.delayed or (DELAYED if args.capture is None else None)
    svg = render(json.loads(source.read_text()), json.loads(delayed.read_text()) if delayed else None)
    if args.check:
        if FIGURE.read_text() != svg:
            parser.exit(1, "Live-reload figure differs from the captured edges.\n")
        print("Live-reload figure matches the captured edges.")
    else:
        print(svg, end="")


if __name__ == "__main__":
    main()
