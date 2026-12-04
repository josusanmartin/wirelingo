#!/usr/bin/env python3
"""Verify all 6 committed OCaml wlcc DeadlineCert/PhaseCert JSONs (4 base core-0 + 2 SDF-placed core-2/core-1) directly in Lean 4's protocol_cert_check."""

from __future__ import annotations

import copy
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
LEAN_DIR = Path(__file__).resolve().parent
BIN = LEAN_DIR / ".lake" / "build" / "bin" / "protocol_cert_check"
DSL_DIR = ROOT / "evidence" / "8x4-release-ttihp27a" / "dsl-sdf"
CERT_FILES = [
    "uart_tx.cert.json",
    "spi_master.cert.json",
    "spi_master_core2.cert.json",
    "ws2812.cert.json",
    "dshot600.cert.json",
    "dshot600_core1.cert.json",
]


def encode_cert_line(c: dict) -> str:
    p, cfg = c["prog"], c["cfg"]
    b = lambda x: 1 if x else 0
    k = lambda s: 0 if s == "attempt" else 1
    cmd = "PHASE_CERT" if str(c.get("certKind", "CERT")).upper() == "PHASE_CERT" else "CERT"
    nums = [
        p["coreIdx"], p["entry"], p["wrapBottom"], p["wrapTop"],
        cfg["divInt"], cfg["divFrac"],
        cfg["outBase"], cfg["outCount"], cfg["sideBase"], cfg["sideCount"],
        b(cfg["sideOpt"]), b(cfg["sidePindir"]), b(cfg["outShr"]), b(cfg["autopull"]),
        cfg["pullThresh"], cfg["fifoDepth"], cfg["txPin"], cfg["ownerLo"], cfg["ownerHi"],
        c["startEv"]["pc"], k(c["startEv"]["kind"]),
        c["endEv"]["pc"], k(c["endEv"]["kind"]),
        c["startNodeIdx"],
        c["claimedMinTicks"], c["claimedMaxTicks"], c["claimedMinClk"], c["claimedMaxClk"],
        len(p["words"]), *p["words"],
        len(c["nodes"]),
    ]
    for n in c["nodes"]:
        nums.extend([
            n["pc"], b(n["isEnd"]), n["loopReg"], b(n["regUnconstrained"]),
            n["regLo"], n["regHi"], n["rankSlope"], n["rankConst"],
            n["remMinSlope"], n["remMinConst"], n["remMaxSlope"], n["remMaxConst"],
            n["nextTaken"], n["nextFallthrough"],
        ])
    return f"{cmd} " + " ".join(map(str, nums)) + "\n"


def run_checker(line: str) -> tuple[int, str]:
    res = subprocess.run([str(BIN)], input=line, text=True, capture_output=True)
    return res.returncode, res.stdout.strip()


def main() -> int:
    if not BIN.is_file():
        print(f"error: missing Lean binary {BIN}", file=sys.stderr)
        return 2

    verdicts = {}
    certs = {}
    for name in CERT_FILES:
        cert = json.loads((DSL_DIR / name).read_text())
        certs[name] = cert
        rc, out = run_checker(encode_cert_line(cert))
        expected = (
            f"ACCEPT minTicks={cert['claimedMinTicks']} maxTicks={cert['claimedMaxTicks']} "
            f"minClk={cert['claimedMinClk']} maxClk={cert['claimedMaxClk']}"
        )
        assert rc == 0 and out == expected, f"{name}: unexpected Lean response rc={rc}, {out!r} != {expected!r}"
        verdicts[name] = {"kind": cert.get("certKind", "cert"), "verdict": out}

    uart = certs["uart_tx.cert.json"]
    # Negative control 1: tighten claimedMaxClk by 1 -> must REJECT
    bad_clk = copy.deepcopy(uart)
    bad_clk["claimedMaxClk"] -= 1
    rc1, out_bad_clk = run_checker(encode_cert_line(bad_clk))
    assert rc1 != 0 and out_bad_clk.startswith("REJECT "), f"expected REJECT on bad clock bound, got rc={rc1} {out_bad_clk!r}"

    # Negative control 2: flip JMP condition bit in word 3 (breaking loop decrement) -> must REJECT
    bad_word = copy.deepcopy(uart)
    bad_word["prog"]["words"][3] ^= (1 << 16)
    rc2, out_bad_word = run_checker(encode_cert_line(bad_word))
    assert rc2 != 0 and out_bad_word.startswith("REJECT "), f"expected REJECT on mutated JMP word, got rc={rc2} {out_bad_word!r}"

    # Negative control 3: non-canonical 33-bit instruction word (w + 2^32) -> must PARSE_ERROR
    wide_word = copy.deepcopy(uart)
    wide_word["prog"]["words"][0] += (1 << 32)
    rc3, out_wide_word = run_checker(encode_cert_line(wide_word))
    assert rc3 != 0 and out_wide_word.startswith("PARSE_ERROR "), f"expected PARSE_ERROR on >=2^32 word, got rc={rc3} {out_wide_word!r}"

    # Negative control 4: mutate dshot600 PHASE_CERT delay word by 1 tick -> must REJECT
    bad_dshot = copy.deepcopy(certs["dshot600.cert.json"])
    bad_dshot["prog"]["words"][23] -= (1 << 18)
    rc4, out_bad_dshot = run_checker(encode_cert_line(bad_dshot))
    assert rc4 != 0 and out_bad_dshot.startswith("REJECT "), f"expected REJECT on mutated dshot600 word, got rc={rc4} {out_bad_dshot!r}"

    print(json.dumps({
        "check": "wlcc_to_lean_certs",
        "verified_certs": verdicts,
        "negative_controls_rejected": [out_bad_clk, out_bad_word, out_wide_word, out_bad_dshot],
        "result": "pass",
    }))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
