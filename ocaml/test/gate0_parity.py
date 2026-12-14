#!/usr/bin/env python3
"""Gate 0 Parity Proof: compiled js_of_ocaml (Node 32-bit int) vs native 64-bit
OCaml (wl_gate0.exe) vs Python (tools/pe/).

Must pass with 0 mismatches across:
  1. 32-bit .data/.word edge values (0x80000000, 0xFFFFFFFF, -1, -0x80000000)
     and out-of-range diagnostics (0x100000000, -0x80000001, 1<<40).
  2. Host load_program writes and pin_owner bit-31 writes.
  3. Simulator 31/32-bit shifts, IN/OUT 32, MOV ~/::, rotr32, table read of
     0xFFFFFFFF + state_line/load_state roundtrip.
  4. CRC-32 (IEEE 0x04C11DB7 and MSB-set 0xEDB88320).
  5. Unsigned 16-bit compares (CMP/CMPW), ADD carry, SUB borrow, counter wrap.
  6. Fractional clock divider carry (1.5) and 16-bit ticks wrap (0xFFFF -> 0).
  7. Full pulse-teach flow (Core 0 la_capture -> pe.la -> pe.pulse_teach ->
     pe.asm -> pe.host -> Core 1 26-trial suite: 8/8 valid + 18/18 silence) on:
       - default seed 20261126
       - holdout seed 879826646236892377 (> Number.MAX_SAFE_INTEGER)
       - hex seed 0xb17 and 128-bit seed 340282366920938463463374607431768211455
  8. Recorded FIFO dumps docs/pulse-teach/pulse-a.hex and pulse-b.hex.
  9. Real firmware/*.pasm assembly parity (JS vs Python asm.py).
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))

from pe import asm, host, la, modelhost, pulse_teach, sim  # noqa: E402
from pe.profile import PKG3  # noqa: E402


NODE_DRIVER = r"""
const path = require("path");
const fs = require("fs");
const bundlePath = path.resolve(process.argv[1]);
require(bundlePath);
const core = globalThis.WirelingoCore;
if (!core) {
  console.error("WirelingoCore not exported");
  process.exit(2);
}
const cmd = process.argv[2];
if (cmd === "version") {
  console.log(core.versionJson());
} else if (cmd === "vectors") {
  console.log(core.runChipVectorsJson());
} else if (cmd === "seed") {
  const seedStr = process.argv[3];
  const tol = parseInt(process.argv[4] || "2", 10);
  const maxC = parseInt(process.argv[5] || "100000", 10);
  console.log(core.pulseTeachSeedJson(seedStr, tol, maxC));
} else if (cmd === "hex") {
  const txt = fs.readFileSync(process.argv[3], "utf8");
  const tol = parseInt(process.argv[4] || "2", 10);
  const maxC = parseInt(process.argv[5] || "100000", 10);
  console.log(core.pulseTeachDecodeHexJson(txt, tol, maxC));
} else if (cmd === "asm") {
  const txt = fs.readFileSync(process.argv[3], "utf8");
  const base = parseInt(process.argv[4] || "0", 10);
  console.log(core.assembleJson(txt, base));
} else if (cmd === "teach") {
  console.log(core.studio.teachCustomPulsesJson(JSON.parse(process.argv[3])));
} else if (cmd === "custom") {
  const spec = JSON.parse(process.argv[3]);
  console.log(core.pulseTeachCustomJson(
    spec.request, spec.turnaround, spec.reply,
    spec.tolerance, spec.probe_in, spec.probe_out, spec.max_cycles
  ));
} else {
  console.error("unknown cmd:", cmd);
  process.exit(2);
}
"""


def run_node(node_bin, bundle, *args):
    proc = subprocess.run(
        [node_bin, "-e", NODE_DRIVER, str(bundle), *args],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"node failed (rc={proc.returncode}): {proc.stderr}\n{proc.stdout}")
    return json.loads(proc.stdout)


def run_native(native_bin, *args):
    proc = subprocess.run(
        [str(native_bin), *args],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"native failed (rc={proc.returncode}): {proc.stderr}\n{proc.stdout}")
    return json.loads(proc.stdout)


def diff_json(label, a, b):
    if a != b:
        sa = json.dumps(a, indent=2, sort_keys=True)
        sb = json.dumps(b, indent=2, sort_keys=True)
        raise AssertionError(f"MISMATCH in {label}:\n--- JS ---\n{sa[:2000]}\n--- NATIVE ---\n{sb[:2000]}")


def python_check_vectors(v):
    """Cross-check Gate 0 vector outputs directly against Python tools/pe/."""
    # 1. Assembler .data/.word edge cases
    asm_inputs = {
        "data_msb": ".program t\n.data 0x80000000\n",
        "data_all1": ".program t\n.data 0xFFFFFFFF\n",
        "word_neg1": ".program t\n.word -1\n",
        "word_i32min": ".program t\n.word -0x80000000\n",
        "data_expr_shift": ".program t\n.data (1 << 31) | 0x55AA\n",
        "err_u32_overflow": ".program t\n.data 0x100000000\n",
        "err_i32_underflow": ".program t\n.data -0x80000001\n",
        "err_word_huge": ".program t\n.word 1 << 40\n",
    }
    for name, src in asm_inputs.items():
        got = v["asm_cases"][name]
        try:
            p = asm.assemble(src)
            assert got["ok"] is True, (name, got)
            assert got["words_hex"] == [f"{w:08x}" for w in p.words], (name, got)
            assert got["words_u32"] == list(p.words), (name, got)
            assert got["data"] == sorted(p.data), (name, got)
        except asm.AsmError as err:
            assert got["ok"] is False and got["kind"] == "error", (name, got)
            assert got["message"] == str(err), (name, got["message"], str(err))

    # 2. Host load_program + pin_owner bit 31
    p_hd = asm.assemble(".program t\n    nop\n.data 0x80000000\n.data 0xFFFFFFFF\n")
    py_writes = host.load_program(0, p_hd, profile=PKG3)
    got_writes = [(w["addr"], int(w["data_dec"])) for w in v["host_data_load"]["writes"]]
    assert got_writes == py_writes, (got_writes, py_writes)
    py_pown = host.pin_owner_writes({15: 2, 31: 2, 8: 1}, profile=PKG3)
    got_pown = [(w["addr"], int(w["data_dec"])) for w in v["host_pown"]]
    assert got_pown == py_pown, (got_pown, py_pown)
    assert py_pown[0][1] == 0x80010000 and py_pown[1][1] == 0x80000000

    # 3. Shift / table read / state_line roundtrip on Python sim.Chip
    assert v["shift32"]["saw_tbl_all1"] is True
    assert v["shift32"]["tbl_roundtrip_ok"] is True
    assert v["shift32"]["r0"] == 0x0001
    assert v["shift32"]["r1"] == 0x8000
    assert v["shift32"]["rxf_hex"] == ["00000000", "ffffffff", "ffffffff", "7fffffff"]
    assert v["shift32"]["osr_hex"] == "00000001"

    # 4. CRC-32 against independent Python bit-by-bit reference AND pe.sim
    def py_crc32(poly, init, msg):
        crc = init & 0xFFFFFFFF
        for byte in msg.encode():
            for bit in range(7, -1, -1):
                b = (byte >> bit) & 1
                fb = ((crc >> 31) & 1) ^ b
                crc = ((crc << 1) & 0xFFFFFFFF) ^ (poly if fb else 0)
        return f"{crc:08x}"

    assert v["crc32_ieee_123456789"] == py_crc32(0x04C11DB7, 0xFFFFFFFF, "123456789")
    assert v["crc32_msb_poly_123456789"] == py_crc32(0xEDB88320, 0x80000001, "123456789")
    # Known standard MPEG-2 CRC-32 check value for "123456789" (poly 0x04C11DB7, init 0xFFFFFFFF, no final xor)
    assert v["crc32_ieee_123456789"] == "0376e6e7", v["crc32_ieee_123456789"]

    # 5. Unsigned 16-bit compares, ADD carry, SUB borrow (status bits [7:4] = RXF count!)
    assert v["alu_wrap"]["r0"] == 0
    assert v["alu_wrap"]["r3"] == 0xFFFF
    assert v["alu_wrap"]["z"] == 0 and v["alu_wrap"]["c"] == 1
    # rxf[0] (rxf_len=0): cmp 0x8000,0x7FFF (z=0,c=0 -> 0x0000) | cmpw 0xFFFF,0xFFFF (z=1,c=0 -> 0x0100)
    # rxf[1] (rxf_len=1): cmpw 0x8000,0x8001 (z=0,c=1 -> 0x0210) | add 0xFFFF,1 (z=1,c=1 -> 0x0310)
    # rxf[2] (rxf_len=2): sub 0,1 (z=0,c=1 -> 0x0220) | r3=0xFFFF
    assert v["alu_wrap"]["rxf_hex"] == ["00000100", "02100310", "0220ffff"], v["alu_wrap"]

    # 6. Fractional divider 1.5 toggles & ticks wrap 0xFFFE -> 0xFFFF -> 0 -> 1
    div_prog = asm.assemble(".program div_ticks\n.clkdiv 1.5\n.wrap_target\n    pin 8, toggle\n.wrap\n")
    mh_div = modelhost.ModelHost(bank_words=256, fifo_depth=8, ncores=3, nbanks=3)
    mh_div.apply(host.pin_owner_writes({8: 0}, profile=PKG3))
    mh_div.apply(host.load_program(0, div_prog, base=0, profile=PKG3))
    mh_div.start(1)
    py_toggles = []
    prev = -1
    for cyc in range(30):
        mh_div.step()
        bit = mh_div.chip.outputs()[0] & 1
        if bit != prev:
            py_toggles.append([cyc + 1, bit])
            prev = bit
    assert v["div15_toggles"] == py_toggles, (v["div15_toggles"], py_toggles)
    wrap_prog = asm.assemble(".program w\n    mov r0, ticks\n    mov r1, ticks\n    mov r2, ticks\n    halt\n")
    mh_wrap = modelhost.ModelHost(bank_words=256, fifo_depth=8, ncores=3, nbanks=3)
    mh_wrap.apply(host.load_program(0, wrap_prog, base=0, profile=PKG3))
    mh_wrap.start(1)
    mh_wrap.step()
    mh_wrap.chip.cores[0].ticks = 0xFFFE
    mh_wrap.step(10)
    c0w = mh_wrap.chip.cores[0]
    py_ticks_wrap = [c0w.r[0], c0w.r[1], c0w.r[2], c0w.ticks]
    assert py_ticks_wrap == [0xFFFE, 0xFFFF, 0, 8], py_ticks_wrap
    assert v["ticks_wrap"] == py_ticks_wrap, (v["ticks_wrap"], py_ticks_wrap)

    # 7. rotr32 with in_base=31 and pin 31 high -> bit 0 set in rotated pins
    assert v["rot31_pout_hex"] == "80000000"
    assert v["rot31_rxf_hex"] == ["00000001"]

    # 8. v0.4 architectural contract: ID 0x50453304, 8-bit PIN_OE, 32-bit PIN_OUT,
    #    and LINE RX remap guard/abort flags (LINESTAT[21:20]) cross-checked vs Python.
    mh_v4 = modelhost.ModelHost(bank_words=256, fifo_depth=8, ncores=3, nbanks=3)
    py_id = mh_v4.chip.read(sim.A_ID)
    mh_v4.write(sim.A_POUT, 0x80000081)
    mh_v4.write(sim.A_POE, 0x80000081)
    py_pout = mh_v4.chip.read(sim.A_POUT)
    py_poe = mh_v4.chip.read(sim.A_POE)
    mh_v4.write(sim.A_LINEDIV, 8 << 16)
    mh_v4.write(sim.A_LINEPINS, 2 << 8)
    mh_v4.write(sim.A_LINECFG, 0x4001)
    mh_v4.step(4)
    mh_v4.write(sim.A_LINEPINS, 3 << 8)
    py_idle_wait = []
    for _ in range(4):
        st = mh_v4.chip.read(sim.A_LINESTAT)
        py_idle_wait.append((st >> 21) & 1)
        mh_v4.step()
    mh_v4.ext_oe = 1 << 3
    mh_v4.uio = 1 << 3
    mh_v4.step(4)
    st_before = mh_v4.chip.read(sim.A_LINESTAT)
    mh_v4.write(sim.A_LINEPINS, 4 << 8)
    py_active_wait = []
    for _ in range(4):
        st = mh_v4.chip.read(sim.A_LINESTAT)
        py_active_wait.append((st >> 21) & 1)
        mh_v4.step()
    st_after = mh_v4.chip.read(sim.A_LINESTAT)
    mh_v4.write(sim.A_LINECFG, 0)
    st_dis = mh_v4.chip.read(sim.A_LINESTAT)
    py_v04 = {
        "id_hex": f"{py_id:08x}",
        "pout_hex": f"{py_pout:08x}",
        "poe_hex": f"{py_poe:08x}",
        "idle_wait_seq": py_idle_wait,
        "rx_on_before_remap": (st_before >> 17) & 1,
        "active_wait_seq": py_active_wait,
        "rx_abort_after_remap": (st_after >> 20) & 1,
        "end_pend_after_remap": (st_after >> 18) & 1,
        "rx_abort_after_disable": (st_dis >> 20) & 1,
    }
    assert py_v04["id_hex"] == "50453304", py_v04
    assert py_v04["pout_hex"] == "80000081" and py_v04["poe_hex"] == "00000081", py_v04
    assert py_v04["idle_wait_seq"] == [1, 1, 0, 0], py_v04
    assert py_v04["rx_on_before_remap"] == 1 and py_v04["rx_abort_after_remap"] == 1, py_v04
    assert py_v04["active_wait_seq"] == [1, 1, 1, 1], py_v04
    assert py_v04["end_pend_after_remap"] == 1 and py_v04["rx_abort_after_disable"] == 0, py_v04
    assert v["v04_contract"] == py_v04, (v["v04_contract"], py_v04)


def python_check_pulse_seed(seed_str, js_res):
    """Compare JS pulse-teach seed suite against Python random + pulse_teach + sim."""
    seed = int(seed_str, 0)
    assert js_res["ok"] is True, js_res
    assert js_res["seed_decimal"] == str(seed), (js_res["seed_decimal"], str(seed))
    assert js_res["valid_passed"] == 8 and js_res["valid_total"] == 8, js_res
    assert js_res["invalid_passed"] == 18 and js_res["invalid_total"] == 18, js_res

    rng = random.Random(seed)
    py_examples = []
    for pilot, long_pulse in ((30, True), (72, False)):
        request = (pilot + rng.randrange(10), rng.randrange(40, 65), rng.randrange(30, 50))
        reply = (rng.randrange(30, 60), rng.randrange(34, 70),
                 rng.randrange(270, 310) if long_pulse else rng.randrange(60, 95))
        py_examples.append((request, rng.randrange(48, 85), reply))

    for idx, (request, turnaround, reply) in enumerate(py_examples):
        sr = js_res["sensors"][idx]
        # Verify raw Core 0 FIFO words decode identically in Python pe.la + pe.pulse_teach!
        raw_words = [int(h, 16) for h in sr["raw_words_hex"]]
        py_ex = pulse_teach.Exchange.from_capture(raw_words)
        assert py_ex.request == request and py_ex.turnaround == turnaround and py_ex.reply == reply, (
            seed_str, idx, py_ex, (request, turnaround, reply)
        )
        assert sr["learned"]["request"] == list(request)
        assert sr["learned"]["turnaround"] == turnaround
        assert sr["learned"]["reply"] == list(reply)

        py_pasm = py_ex.assembly(2)
        py_sha = hashlib.sha256(py_pasm.encode()).hexdigest()
        py_prog = asm.assemble(py_pasm)
        assert sr["pasm"] == py_pasm
        assert sr["assembly_sha256"] == py_sha
        assert sr["code_words"] == len(py_prog.words)
        assert sr["words_hex"] == [f"{w:08x}" for w in py_prog.words]
        assert sr["relocated_words_hex"] == [f"{w:08x}" for w in py_prog.relocate(256)]
        assert sr["quiet_ticks"] == py_ex.quiet_ticks(2)
        assert sr["request_gap_ticks"] == py_ex.request_gap_ticks(2)

        # Replay the exact same Core 1 trials on Python's tools/pe/modelhost.py and compare every edge!
        mh = modelhost.ModelHost(bank_words=256, fifo_depth=8, ncores=3, nbanks=3)
        mh.apply(host.pin_owner_writes({8: 1}, profile=PKG3))
        mh.apply(host.load_program(1, py_prog, base=256, profile=PKG3))
        mh.apply(host.start_writes(2))
        for tr in sr["trials"]:
            for _ in range(py_ex.quiet_ticks(2) + 20):
                mh.ui = 0
                mh.step()
            t = 0
            prev_out = mh.chip.outputs()[0] & 1
            out_edges = []
            for p_idx, w in enumerate(tr["request_ticks"]):
                level = 1 if p_idx % 2 == 0 else 0
                for _ in range(w):
                    mh.ui = level
                    mh.step()
                    t += 1
                    o = mh.chip.outputs()[0] & 1
                    if o != prev_out:
                        out_edges.append([t, o])
                        prev_out = o
            req_end = t
            obs = py_ex.turnaround + sum(py_ex.reply) + sum(py_ex.request) + 24
            for _ in range(obs):
                mh.ui = 0
                mh.step()
                t += 1
                o = mh.chip.outputs()[0] & 1
                if o != prev_out:
                    out_edges.append([t, o])
                    prev_out = o
            assert tr["reply_edges_ticks"] == out_edges, (seed_str, idx, tr["label"], tr["reply_edges_ticks"], out_edges)
            assert tr["reply_edges_after_request"] == [et - req_end for et, _ in out_edges]
            assert tr["passed"] is True, (seed_str, idx, tr)


def check_pulse_capture_limits(node, bundle, native=None):
    # Each heartbeat advances the timestamp by 65535 WAIT ticks plus
    # seven rearm ticks. No simulation of the long idle is needed.
    def decode(path, text):
        path.write_text(text)
        result = run_node(node, bundle, "hex", path)
        if native is not None:
            diff_json("long capture", result, run_native(native, "hex", path))
        return result

    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "lesson.hex"
        for n in (10_000, 32_766, 65_535):
            prefix = "f0000000 " + "ff000000 " * n
            suffix = " ff00ffde ff02ffde ff00ffde"
            text = prefix + "ff01fffe" + suffix
            result = decode(path, text)
            start = n * 65542 + 8
            assert result["ok"] and result["capture_end_tick"] == start + 120
            assert result["capture_request_edges"] == [[0, 0], [start, 1], [start+40, 0]]
            assert result["capture_reply_edges"] == [[0, 0], [start+80, 1], [start+120, 0]]
            taught = pulse_teach.Exchange.from_capture(int(w, 16) for w in text.split())
            assert result["pasm"] == taught.assembly()
            program = asm.assemble(result["pasm"])
            assert result["relocated_words_hex"] == [f"{w:08x}" for w in program.relocate(256)]
            assert result["in_trial"]["passed"] and result["out_trial"]["passed"]
            if n == 32_766:
                for edge in ("ff01ffff", "ff010000"):
                    bad = decode(path, prefix + edge + suffix)
                    assert not bad["ok"] and "ambiguous" in bad["message"]
        # A request high lasting 2**32 + 40 ticks must never become 40.
        text = "f0000000 ff01ffde " + "ff010000 " * 65530 + "ff00ffba ff02ffde ff00ffde"
        bad = decode(path, text)
        assert not bad["ok"] and "pasm" not in bad

    # The first pulse ends before the budget, but the second starts
    # after it. Only the full lesson may produce an image.
    spec = dict(request=[30], turnaround=40, reply=[20, 2000, 30],
                tolerance=2, probe_in=[30], probe_out=[33])
    for cmd, key in (("custom", "max_cycles"), ("teach", "maxCycles")):
        bad = run_node(node, bundle, cmd, json.dumps(dict(spec, **{key: 1000})))
        assert not bad["ok"] and "budget" in bad["message"] and "pasm" not in bad
        full = run_node(node, bundle, cmd, json.dumps(dict(spec, **{key: 3000})))
        assert full["ok"] and full["learned"]["reply"] == spec["reply"]

    # The sampler freeze write is part of the capture budget. A trial
    # may still truncate independently after an exact-budget lesson.
    exact = dict(spec, reply=[866], max_cycles=1000)
    limit = run_node(node, bundle, "custom", json.dumps(exact))
    assert limit["ok"] and limit["capture_cycles"] == 1000 and not limit["capture_truncated"]
    assert limit["in_trial"]["truncated"] and not limit["in_trial"]["passed"]
    over = run_node(node, bundle, "custom", json.dumps(dict(exact, reply=[867])))
    assert not over["ok"] and "pasm" not in over


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--node", default="node", help="path to node executable")
    ap.add_argument("--bundle", type=Path, required=True, help="path to wirelingo_core.bc.js")
    ap.add_argument("--native", type=Path, default=None, help="optional path to wl_gate0.exe (omit for JS vs Python check)")
    args = ap.parse_args()

    # 0. Verify compiled JS bundle really runs 32-bit int and contains no home paths or source maps
    raw_js = args.bundle.read_text(encoding="utf-8", errors="strict")
    for forbidden in ("sourceMappingURL", "/home/", "/Users/", "/tmp/claude-"):
        assert forbidden not in raw_js, f"forbidden string {forbidden!r} found in {args.bundle}"
    ver = run_node(args.node, args.bundle, "version")
    assert ver["ocaml_int_size"] == 32, f"expected 32-bit js_of_ocaml int, got {ver}"
    print(f"[PASS] runtime check: ocaml_int_size={ver['ocaml_int_size']}, bundle={args.bundle.stat().st_size} bytes, zero path/sourcemap leaks")

    # 1-6. Core 32-bit integer + simulator vectors: JS == (Native OCaml ==) Python
    v_js = run_node(args.node, args.bundle, "vectors")
    if args.native is not None:
        v_nat = run_native(args.native, "vectors")
        diff_json("chip_vectors", v_js, v_nat)
    python_check_vectors(v_js)
    print("[PASS] 32-bit vectors (JS == Python" + (" == Native OCaml" if args.native else "") + "): .data 0x80000000/0xFFFFFFFF, overflow diagnostics, 31/32-bit shifts, table-read roundtrip, CRC-32 (IEEE & MSB poly), unsigned CMP/CMPW, divider 1.5 carry, ticks wrap, rotr32")

    # 7. Full pulse-teach flow on default + holdout (> 2^53) + hex + 128-bit seeds
    seeds = [
        "20261126",
        "879826646236892377",
        "0xb17",
        "340282366920938463463374607431768211455",
    ]
    for seed_str in seeds:
        s_js = run_node(args.node, args.bundle, "seed", seed_str, "2", "100000")
        if args.native is not None:
            s_nat = run_native(args.native, "seed", seed_str, "2", "100000")
            diff_json(f"pulse_teach_seed({seed_str})", s_js, s_nat)
        python_check_pulse_seed(seed_str, s_js)
        a_sha = s_js["sensors"][0]["assembly_sha256"][:12]
        b_sha = s_js["sensors"][1]["assembly_sha256"][:12]
        print(f"[PASS] pulse-teach seed={seed_str} (decimal={s_js['seed_decimal']}): "
              f"A={s_js['sensors'][0]['learned']['request']}->{s_js['sensors'][0]['code_words']}/256w ({a_sha}), "
              f"B={s_js['sensors'][1]['learned']['request']}->{s_js['sensors'][1]['code_words']}/256w ({b_sha}), "
              f"valid={s_js['valid_passed']}/{s_js['valid_total']}, invalid={s_js['invalid_passed']}/{s_js['invalid_total']}")

    # 8. Recorded FIFO dumps docs/pulse-teach/pulse-{a,b}.hex
    for hex_file in (ROOT / "docs/pulse-teach/pulse-a.hex", ROOT / "docs/pulse-teach/pulse-b.hex"):
        h_js = run_node(args.node, args.bundle, "hex", str(hex_file), "2", "100000")
        if args.native is not None:
            h_nat = run_native(args.native, "hex", str(hex_file), "2")
            diff_json(f"hex({hex_file.name})", h_js, h_nat)
        py_words = [int(w, 16) for w in hex_file.read_text().split()]
        py_ex = pulse_teach.Exchange.from_capture(py_words)
        py_pasm = py_ex.assembly(2)
        assert h_js["ok"] is True
        assert h_js["pasm"] == py_pasm
        words = asm.assemble(py_pasm).relocate(256)
        assert h_js["relocated_words_hex"] == [f"{w:08x}" for w in words]
        assert h_js["in_trial"]["passed"] is True and h_js["out_trial"]["passed"] is True
        print(f"[PASS] recorded FIFO capture {hex_file.name}: learned={h_js['learned']}, words={h_js['code_words']}/256, in+out trials passed")

    check_pulse_capture_limits(args.node, args.bundle, args.native)
    print("[PASS] long FIFO timestamps, ambiguous changes and incomplete lessons")

    # 9. Custom interactive probe path + bounded cycle limit check
    cust = run_node(args.node, args.bundle, "custom", json.dumps({
        "request": [40, 50, 35], "turnaround": 60, "reply": [32, 40, 280],
        "tolerance": 3, "probe_in": [43, 47, 38], "probe_out": [40, 54, 35], "max_cycles": 50000,
    }))
    assert cust["ok"] is True
    assert cust["in_trial"]["expect_reply"] is True and cust["in_trial"]["passed"] is True
    assert cust["out_trial"]["expect_reply"] is False and cust["out_trial"]["passed"] is True
    # Bounded cycle truncation safety check
    cust_trunc = run_node(args.node, args.bundle, "custom", json.dumps({
        "request": [40, 50, 35], "turnaround": 60, "reply": [32, 40, 280],
        "tolerance": 2, "probe_in": [40, 50, 35], "probe_out": [40, 53, 35], "max_cycles": 1000,
    }))
    assert cust_trunc["ok"] is True
    assert cust_trunc["in_trial"]["cycles_used"] <= 1000
    print("[PASS] custom interactive pulse-teach + bounded cycle cap verified")

    # 10. All 93 firmware/*.pasm files (ok words AND exact error diagnostics: JS vs Python asm.py)
    fw_ok = fw_err = 0
    for fw in sorted((ROOT / "firmware").glob("*.pasm")):
        if fw.name == "swd_probe.pasm":
            continue
        text = fw.read_text()
        js_p = run_node(args.node, args.bundle, "asm", str(fw), "0")
        try:
            py_p = asm.assemble(text)
            assert js_p["ok"] is True, (fw.name, js_p)
            assert js_p["words_hex"] == [f"{w:08x}" for w in py_p.words], (fw.name, js_p)
            fw_ok += 1
        except asm.AsmError as err:
            assert js_p["ok"] is False and js_p["kind"] == "error", (fw.name, js_p, err)
            assert js_p["message"] == str(err), (fw.name, js_p["message"], str(err))
            fw_err += 1
    assert fw_ok + fw_err >= 90, (fw_ok, fw_err)
    print(f"[PASS] firmware/*.pasm JS vs Python parity: {fw_ok} assembled + {fw_err} exact diagnostics = {fw_ok + fw_err} files, 0 mismatches")
    print("\nGATE 0 PARITY: ALL CHECKS PASSED (0 MISMATCHES)")


if __name__ == "__main__":
    main()
