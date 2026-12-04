#!/usr/bin/env python3
"""Programmatic verification, differential checks, and negative controls for
the Lean-verified `uart_tx.pasm` deadline certificate and waveform proofs.

Checks performed:
1. Live assembly binding: assembles `firmware/uart_tx.pasm` via `tools/pe/asm.py`,
   checks exact word-for-word equality with the Lean binary `uart_tx_cert_check`
   (`Wirelingo.uartTxWordsRaw`), checks assembler metadata and `tools/pe/timing.py`
   agreement.
2. Untrusted Python certificate producer -> Lean-verified `uart_tx_cert_check`
   across multiple cores, pins, and integer/fractional dividers.
3. Cycle-accurate differential verification against `tools/pe/sim.py` (`sim.Chip`)
   across all 256 byte values (`0x00..0xFF`), multiple dividers, organically
   reached fractional phases (`facc = 0, 127, 255`), consecutive identical bits
   (`0x00`, `0xFF`, `0x0F`), stalled side-set high before push, back-to-back
   framing, and empty-FIFO idle-ready hold/resume.
4. Automated failing negative controls:
   - 1-tick delay errors in assembled `uart_tx` instructions (CLI + Lean proof)
   - Forged loop bound, non-terminating loops, flat ranking measure, bypassed
     end wrap, excluded opcodes (`mov osr, [r0]`, `halt`, `wait`), wrong pin owner
   - Dropped fractional carry, off-by-1 upper/lower clock bounds, illegal
     dividers (CLI + Lean proof)
   - Admitted `sorry` proof mutation (Lean kernel with `-DwarningAsError=true`)

All Lean source mutations live strictly in disposable `/tmp` files; no checked-in
file is ever modified.
"""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(REPO / "tools"))

from pe import asm, host, isa, sim, timing  # noqa: E402

CERT_BIN = HERE / ".lake/build/bin/uart_tx_cert_check"
UART_TX_PASM = REPO / "firmware/uart_tx.pasm"


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def tick_clock(div_int: int, div_frac: int, f0: int, k: int) -> int:
    return k * div_int + (f0 + k * div_frac) // 256


def tick_to_clk_min(div_int: int, div_frac: int, n: int) -> int:
    return n * div_int + (n * div_frac) // 256


def tick_to_clk_max(div_int: int, div_frac: int, n: int) -> int:
    return n * div_int + (n * div_frac + 255) // 256


def uniform_owner_word(core_idx: int) -> int:
    return sum((core_idx & 3) << (2 * i) for i in range(16))


def run_cert_cli(line: str) -> tuple[int, str]:
    result = subprocess.run(
        [str(CERT_BIN)],
        input=line + "\n",
        text=True,
        capture_output=True,
        check=False,
        timeout=30,
    )
    return result.returncode, result.stdout.strip()


def format_cert_line(
    *,
    core_idx: int,
    entry: int,
    wrap_bottom: int,
    wrap_top: int,
    div_int: int,
    div_frac: int,
    out_base: int,
    out_count: int,
    side_base: int,
    side_count: int,
    side_opt: int,
    side_pindir: int,
    out_shr: int,
    autopull: int,
    pull_thresh: int,
    fifo_depth: int,
    tx_pin: int,
    owner_lo: int,
    owner_hi: int,
    start_pc: int,
    start_kind: int,
    end_pc: int,
    end_kind: int,
    start_node_idx: int,
    min_ticks: int,
    max_ticks: int,
    min_clk: int,
    max_clk: int,
    words: list[int],
    nodes: list[tuple[int, ...]],
) -> str:
    header = [
        core_idx, entry, wrap_bottom, wrap_top, div_int, div_frac,
        out_base, out_count, side_base, side_count, side_opt, side_pindir,
        out_shr, autopull, pull_thresh, fifo_depth, tx_pin, owner_lo, owner_hi,
        start_pc, start_kind, end_pc, end_kind, start_node_idx,
        min_ticks, max_ticks, min_clk, max_clk, len(words),
    ]
    tokens = ["CERT"] + [str(x) for x in header] + [str(w) for w in words]
    tokens.append(str(len(nodes)))
    for node in nodes:
        assert len(node) == 14
        tokens.extend(str(x) for x in node)
    return " ".join(tokens)


def build_uart_tx_cert_dict(
    prog: asm.Program,
    *,
    core_idx: int = 0,
    tx_pin: int = 8,
    div_int: int = 52,
    div_frac: int = 21,
) -> dict:
    """Untrusted Python certificate producer for `uart_tx.pasm`."""
    base = core_idx * 256
    words = prog.relocate(base)
    owner = uniform_owner_word(core_idx)
    out_shr, autopull, pull_thresh = prog.config.get("shift_out", (False, False, 32))
    # Threshold 32 encodes as 0 in SHIFTCTRL (docs/isa.md §6.3).
    pull_thresh_enc = 0 if pull_thresh == 32 else pull_thresh
    # Node tuple:
    # (pc, isEnd, loopReg, regUnc, regLo, regHi, rankSlope, rankConst,
    #  remMinSlope, remMinConst, remMaxSlope, remMaxConst, nextTaken, nextFallthrough)
    nodes = [
        (base + 1, 0, 0, 1, 0, 0, 0, 17, 0, 72, 0, 72, 1, 1),
        (base + 2, 0, 0, 0, 0, 7, 2, 2, 8, 8, 8, 8, 2, 2),
        (base + 3, 0, 0, 0, 0, 7, 2, 1, 8, 7, 8, 7, 1, 3),
        (base + 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 3, 3),
    ]
    return dict(
        core_idx=core_idx,
        entry=base,
        wrap_bottom=base + prog.wrap_bottom,
        wrap_top=base + prog.wrap_top,
        div_int=div_int,
        div_frac=div_frac,
        out_base=tx_pin,
        out_count=1,
        side_base=tx_pin,
        side_count=prog.side_count,
        side_opt=prog.side_opt,
        side_pindir=prog.side_pindir,
        out_shr=int(out_shr),
        autopull=int(autopull),
        pull_thresh=pull_thresh_enc,
        fifo_depth=4,
        tx_pin=tx_pin,
        owner_lo=owner,
        owner_hi=owner,
        start_pc=base + 1,
        start_kind=0,  # attempt
        end_pc=base + 0,
        end_kind=0,    # attempt (stop.enter)
        start_node_idx=0,
        min_ticks=72,
        max_ticks=72,
        min_clk=tick_to_clk_min(div_int, div_frac, 72),
        max_clk=tick_to_clk_max(div_int, div_frac, 72),
        words=words,
        nodes=nodes,
    )


def verify_assembly_binding() -> tuple[str, asm.Program]:
    """Bind Lean's `uartTxWordsRaw` directly to live `tools/pe/asm.py` output."""
    src = UART_TX_PASM.read_text()
    prog = asm.assemble(src)

    rc, out = run_cert_cli("UART_TX_WORDS")
    if rc != 0 or not out.startswith("WORDS "):
        raise AssertionError(f"UART_TX_WORDS query failed: rc={rc}, out={out!r}")
    lean_words = [int(tok) for tok in out.split()[1:]]
    if lean_words != prog.words:
        raise AssertionError(
            f"Lean uartTxWordsRaw mismatch vs tools/pe/asm.py: "
            f"lean={[hex(w) for w in lean_words]} asm={[hex(w) for w in prog.words]}"
        )

    assert prog.wrap_bottom == 0, prog.wrap_bottom
    assert prog.wrap_top == 3, prog.wrap_top
    assert prog.side_count == 1, prog.side_count
    assert prog.side_opt == 1, prog.side_opt
    assert prog.side_pindir == 0, prog.side_pindir
    assert prog.config.get("shift_out") == (True, False, 32), prog.config
    assert isa.clkdiv_fields(52.083) == (52, 21)

    # Cross-check against tools/pe/timing.py annotations on firmware/uart_tx.pasm.
    _, timing_results = timing.check_source(src)
    by_name = {r.deadline.name: r for r in timing_results}
    for name in ("start_bit", "data_bit", "last_bit", "frame", "stop_bit"):
        assert by_name[name].status == "PASS", by_name[name]
    for name in ("start_bit", "data_bit", "last_bit"):
        assert (by_name[name].lo, by_name[name].hi) == (8, 8)
        assert (by_name[name].lo_clk, by_name[name].hi_clk) == (
            tick_to_clk_min(52, 21, 8),
            tick_to_clk_max(52, 21, 8),
        )
    assert (by_name["frame"].lo, by_name["frame"].hi) == (72, 72)
    assert (by_name["frame"].lo_clk, by_name["frame"].hi_clk) == (
        tick_to_clk_min(52, 21, 72),
        tick_to_clk_max(52, 21, 72),
    )
    return src, prog


def verify_positive_certificates(prog: asm.Program) -> list[dict]:
    cases = [
        (0, 8, 52, 21),
        (0, 8, 1, 0),
        (1, 9, 2, 0),
        (2, 10, 3, 128),
        (2, 15, 1, 1),
        (3, 0, 65535, 255),
    ]
    accepted = []
    for core_idx, tx_pin, div_int, div_frac in cases:
        cert = build_uart_tx_cert_dict(
            prog, core_idx=core_idx, tx_pin=tx_pin, div_int=div_int, div_frac=div_frac
        )
        rc, out = run_cert_cli(format_cert_line(**cert))
        expected = (
            f"ACCEPT minTicks=72 maxTicks=72 "
            f"minClk={cert['min_clk']} maxClk={cert['max_clk']}"
        )
        if rc != 0 or out != expected:
            raise AssertionError(
                f"positive cert rejected for {(core_idx, tx_pin, div_int, div_frac)}: "
                f"rc={rc}, out={out!r}, expected={expected!r}"
            )
        accepted.append(
            {
                "core": core_idx,
                "tx_pin": tx_pin,
                "div": [div_int, div_frac],
                "clk_bounds": [cert["min_clk"], cert["max_clk"]],
            }
        )
    return accepted


def setup_chip(
    prog: asm.Program,
    *,
    core_idx: int,
    tx_pin: int,
    div_int: int,
    div_frac: int,
    ncores: int = 4,
    nbanks: int = 4,
    fifo_depth: int = 4,
) -> sim.Chip:
    from pe.profile import Profile
    chip = sim.Chip(ncores=ncores, nbanks=nbanks, fifo_depth=fifo_depth)
    profile = Profile("lean-diff", ncores=ncores, nbanks=nbanks, bank_words=256, fifo_depth=fifo_depth)
    clkdiv = (div_int << 8) | div_frac
    writes = host.load_program(
        core_idx,
        prog,
        profile=profile,
        out_pins=(tx_pin, 1),
        side_pins=tx_pin,
        clkdiv=clkdiv,
    )
    writes += host.pin_owner_writes({p: core_idx for p in range(32)}, profile=profile)
    writes += [(sim.A_POUT, 0), (sim.A_POE, 1 << tx_pin)]
    writes += host.start_writes(1 << core_idx)
    for addr, data in writes:
        chip.step(we=True, addr=addr, wdata=data)
    # Apply registered CTRL write (restart + enable takes effect on this cycle).
    chip.step()
    core = chip.cores[core_idx]
    assert core.pc == core_idx * 256
    assert core.cnt == 0 and core.facc == 0 and core.dcnt == 0
    assert (chip.pin_out >> tx_pin) & 1 == 0
    return chip


def tx_pin_level(chip: sim.Chip, tx_pin: int) -> int:
    bit = (chip.pin_out >> tx_pin) & 1
    if 8 <= tx_pin <= 14:
        uo_out, _, _ = chip.outputs()
        assert ((uo_out >> (tx_pin - 8)) & 1) == bit
    return bit


def check_one_byte_frame(
    chip: sim.Chip,
    *,
    core_idx: int,
    tx_pin: int,
    div_int: int,
    div_frac: int,
    byte_val: int,
    next_byte: int | None,
) -> tuple[int, int, int]:
    """Starting at the clock where `start` (`pc = base+1, cnt=0, dcnt=0`) is about
    to execute, verify TX pin level on EVERY SINGLE CLOCK across all 10 8-tick
    windows, exact `stop.enter` clock, and either back-to-back next `start` or
    idle-ready entry.
    Returns `(f0, d_frame, d_next_or_stop8)`.
    """
    base = core_idx * 256
    core = chip.cores[core_idx]
    assert core.pc == base + 1 and core.cnt == 0 and core.dcnt == 0
    assert (core.osr & 0xFF) == byte_val
    f0 = core.facc
    assert 0 <= f0 < 256

    expected_bits = [0] + [(byte_val >> i) & 1 for i in range(8)] + [1]
    window_ends = [tick_clock(div_int, div_frac, f0, 8 * (w + 1)) for w in range(10)]
    d_frame = window_ends[8]   # 72 ticks
    d_total = window_ends[9]   # 80 ticks

    assert tick_to_clk_min(div_int, div_frac, 72) <= d_frame <= tick_to_clk_max(div_int, div_frac, 72)
    assert tick_to_clk_min(div_int, div_frac, 80) <= d_total <= tick_to_clk_max(div_int, div_frac, 80)

    stop_seen_at: int | None = None
    fifo_addr = sim.core_reg(core_idx, sim.C_FIFO)
    w_idx = 0

    for t in range(d_total):
        # Detect stop.enter event (attempt of `pull block` at pc=base, cnt=0, dcnt=0).
        if t > 0 and core.pc == base and core.cnt == 0 and core.dcnt == 0 and not core.halted and not core.fault:
            if stop_seen_at is None:
                stop_seen_at = t

        # If back-to-back streaming, push `next_byte` right before `stop.enter`
        # (at clock d_frame - 1, so it is in TXF at clock d_frame).
        if next_byte is not None and t == d_frame - 1:
            chip.step(we=True, addr=fifo_addr, wdata=next_byte)
        else:
            chip.step()

        # After cycle `t`, we are at state `t + 1`.
        t1 = t + 1
        while t1 > window_ends[w_idx]:
            w_idx += 1
        exp = expected_bits[w_idx]
        got = tx_pin_level(chip, tx_pin)
        if got != exp:
            raise AssertionError(
                f"TX mismatch byte=0x{byte_val:02x} div=({div_int},{div_frac}) f0={f0} "
                f"t1={t1} win={w_idx}: got={got} exp={exp}"
            )

        # Explicitly check 0 interior transitions on identical-bit spans.
        if byte_val == 0x00 and 1 <= t1 <= d_frame:
            assert got == 0
        elif byte_val == 0xFF and window_ends[0] < t1 <= d_total:
            assert got == 1
        elif byte_val == 0x0F:
            if window_ends[0] < t1 <= window_ends[4]:
                assert got == 1
            elif window_ends[4] < t1 <= window_ends[8]:
                assert got == 0

    assert stop_seen_at == d_frame, f"stop.enter at {stop_seen_at}, expected {d_frame}"

    if next_byte is not None:
        assert core.pc == base + 1 and core.cnt == 0 and core.dcnt == 0
        assert (core.osr & 0xFF) == next_byte
    else:
        assert core.pc == base and core.cnt == 0 and core.dcnt == 0
        assert core.stalled == 1 and core.halted == 0 and core.fault == 0
    return f0, d_frame, d_total


def verify_differential_sim(prog: asm.Program) -> dict:
    """Differential check against `tools/pe/sim.py` across all 256 bytes,
    multiple dividers, organically reached fractional phases, and idle-ready,
    in BOTH the Lean 4/4/4 model geometry AND the shipping 3/3/8 ttihp27a geometry."""
    total_clocks = 0
    total_frames = 0
    geometries_checked = []

    for geom_name, (ncores, nbanks, fifo_depth) in (
        ("lean_model_4c4b4f", (4, 4, 4)),
        ("shipping_ttihp27a_3c3b8f", (3, 3, 8)),
    ):
        g_clocks = 0
        g_frames = 0
        # 1. All 256 bytes at unity divider (1, 0) on core 0 / tx_pin 8
        #    and fractional divider (3, 128) on core 1 / tx_pin 9.
        for core_idx, tx_pin, div_int, div_frac in [(0, 8, 1, 0), (1, 9, 3, 128)]:
            chip = setup_chip(
                prog,
                core_idx=core_idx,
                tx_pin=tx_pin,
                div_int=div_int,
                div_frac=div_frac,
                ncores=ncores,
                nbanks=nbanks,
                fifo_depth=fifo_depth,
            )
            fifo_addr = sim.core_reg(core_idx, sim.C_FIFO)
            # First tick stalls on empty TXF; side-set must drive TX=1 from initial pin_out=0.
            chip.step()
            assert tx_pin_level(chip, tx_pin) == 1
            assert chip.cores[core_idx].stalled == 1
            # Push byte 0x00 and step until `start` (pc = base + 1, cnt = 0, dcnt = 0).
            chip.step(we=True, addr=fifo_addr, wdata=0x00)
            base = core_idx * 256
            while not (chip.cores[core_idx].pc == base + 1 and chip.cores[core_idx].cnt == 0
                       and chip.cores[core_idx].dcnt == 0):
                chip.step()
                assert tx_pin_level(chip, tx_pin) == 1
            for b in range(256):
                nxt = (b + 1) if b < 255 else None
                _, _, d_tot = check_one_byte_frame(
                    chip, core_idx=core_idx, tx_pin=tx_pin, div_int=div_int, div_frac=div_frac,
                    byte_val=b, next_byte=nxt,
                )
                g_clocks += d_tot
                g_frames += 1

        # 2. Nominal 115200 baud @ 48 MHz (div=(52, 21)): organically reach
        #    f0 = 0, 127, 255 from cold reset via stalled idle ticks, and verify
        #    tightness, special bytes (0x00, 0xFF, 0x0F, 0xF0, 0x55, 0xAA, 0x01, 0x80),
        #    idle-ready extension, and resume after idle!
        special_bytes = [0x00, 0xFF, 0x0F, 0xF0, 0x55, 0xAA, 0x01, 0x80]
        inv21 = pow(21, -1, 256)  # 61, since 21 * 61 ≡ 1 (mod 256)
        observed_nominal: dict[int, tuple[int, int]] = {}

        for target_f0 in (0, 127, 255):
            k_pull = ((target_f0 * inv21) - 8) % 256
            if k_pull == 0:
                k_pull = 256
            chip = setup_chip(
                prog,
                core_idx=0,
                tx_pin=8,
                div_int=52,
                div_frac=21,
                ncores=ncores,
                nbanks=nbanks,
                fifo_depth=fifo_depth,
            )
            fifo_addr = sim.core_reg(0, sim.C_FIFO)
            pull_clk = tick_clock(52, 21, 0, k_pull)
            for t in range(pull_clk):
                if t == pull_clk - 1:
                    chip.step(we=True, addr=fifo_addr, wdata=special_bytes[0])
                else:
                    chip.step()
                assert tx_pin_level(chip, 8) == 1
            for _ in range(tick_clock(52, 21, (k_pull * 21) % 256, 8)):
                chip.step()
                assert tx_pin_level(chip, 8) == 1
            assert chip.cores[0].pc == 1 and chip.cores[0].cnt == 0 and chip.cores[0].dcnt == 0
            assert chip.cores[0].facc == target_f0

            for idx, b in enumerate(special_bytes):
                nxt = special_bytes[idx + 1] if idx + 1 < len(special_bytes) else None
                f0, d_frame, d_tot = check_one_byte_frame(
                    chip, core_idx=0, tx_pin=8, div_int=52, div_frac=21,
                    byte_val=b, next_byte=nxt,
                )
                if idx == 0:
                    assert f0 == target_f0
                    observed_nominal[target_f0] = (d_frame, d_tot)
                g_clocks += d_tot
                g_frames += 1

            for _ in range(1000):
                chip.step()
                assert tx_pin_level(chip, 8) == 1
                assert chip.cores[0].pc == 0 and chip.cores[0].dcnt == 0
                assert chip.cores[0].stalled == 1 and chip.cores[0].halted == 0 and chip.cores[0].fault == 0
            chip.step(we=True, addr=fifo_addr, wdata=0xA5)
            while not (chip.cores[0].pc == 1 and chip.cores[0].cnt == 0 and chip.cores[0].dcnt == 0):
                chip.step()
                assert tx_pin_level(chip, 8) == 1
            _, _, d_tot = check_one_byte_frame(
                chip, core_idx=0, tx_pin=8, div_int=52, div_frac=21, byte_val=0xA5, next_byte=None
            )
            g_clocks += d_tot + 1000
            g_frames += 1

        assert observed_nominal[0] == (3749, 4166), observed_nominal
        assert observed_nominal[255] == (3750, 4167), observed_nominal
        assert 3749 <= observed_nominal[127][0] <= 3750, observed_nominal
        geometries_checked.append(
            {"name": geom_name, "ncores": ncores, "nbanks": nbanks, "fifo_depth": fifo_depth,
             "frames_checked": g_frames, "clocks_checked": g_clocks}
        )
        total_frames += g_frames
        total_clocks += g_clocks

    return {
        "frames_checked": total_frames,
        "clocks_checked": total_clocks,
        "geometries_checked": geometries_checked,
        "all_256_bytes_swept_dividers": [[1, 0], [3, 128]],
        "nominal_115200_phase_witnesses": {
            str(k): {"frame_clk": v[0], "byte_plus_stop_clk": v[1]}
            for k, v in observed_nominal.items()
        },
    }


def expect_cli_reject(label: str, cert: dict, expected_substr: str) -> dict:
    rc, out = run_cert_cli(format_cert_line(**cert))
    if rc != 1 or not out.startswith("REJECT ") or expected_substr not in out:
        raise AssertionError(
            f"negative control {label!r} not rejected as expected: "
            f"rc={rc}, out={out!r}, expected_substr={expected_substr!r}"
        )
    return {"control": label, "kind": "cli", "output": out}


def expect_lean_mutation_reject(
    label: str, rel_file: str, before: str, after: str, expected_substr: str = "error"
) -> dict:
    """Mutate a disposable `/tmp` copy of a Lean file and verify the Lean kernel
    (`lake env lean -DwarningAsError=true`) rejects it with an error."""
    source_path = HERE / rel_file
    text = source_path.read_text()
    if text.count(before) != 1:
        raise AssertionError(f"mutation anchor not unique in {rel_file} for {label}")
    mutated = text.replace(before, after, 1)
    with tempfile.TemporaryDirectory(prefix=f"wirelingo-uart-neg-{label}-") as tmp:
        mut_path = Path(tmp) / source_path.name
        mut_path.write_text(mutated)
        result = subprocess.run(
            ["lake", "env", "lean", "-DwarningAsError=true", str(mut_path)],
            cwd=HERE,
            text=True,
            capture_output=True,
            check=False,
            timeout=600,
        )
        combined = result.stdout + result.stderr
        if result.returncode == 0 or "error" not in combined or expected_substr not in combined:
            raise AssertionError(
                f"Lean kernel failed to reject mutation {label} with {expected_substr!r}: "
                f"rc={result.returncode}\n{combined}"
            )
        first_err = next(
            (line.strip() for line in combined.splitlines() if expected_substr in line),
            "error",
        )
        return {"control": label, "kind": "lean_kernel", "error": first_err}


def verify_negative_controls(src: str, prog: asm.Program) -> list[dict]:
    results = []
    base_cert = build_uart_tx_cert_dict(prog, core_idx=0, tx_pin=8, div_int=52, div_frac=21)

    # --- Category 1: 1-tick delay errors in assembled uart_tx program ---
    # 1a. Mutate `jmp r0--, bitloop [6]` -> `[5]` via tools/pe/asm.py
    src_delay_jmp = src.replace("jmp r0--, bitloop          [6]", "jmp r0--, bitloop          [5]", 1)
    assert src_delay_jmp != src
    prog_delay_jmp = asm.assemble(src_delay_jmp)
    c1a = dict(base_cert, words=prog_delay_jmp.relocate(0))
    results.append(expect_cli_reject("1tick_delay_jmp", c1a, "CertError.tickBoundMismatch 2"))

    # 1b. Mutate `ldi r0, 7 side 0 [7]` -> `[6]` via tools/pe/asm.py
    src_delay_ldi = src.replace("ldi r0, 7           side 0 [7]", "ldi r0, 7           side 0 [6]", 1)
    assert src_delay_ldi != src
    prog_delay_ldi = asm.assemble(src_delay_ldi)
    c1b = dict(base_cert, words=prog_delay_ldi.relocate(0))
    results.append(expect_cli_reject("1tick_delay_ldi", c1b, "CertError.tickBoundMismatch 0"))

    # --- Category 2: Forged loop bound, non-terminating loop, wrong measure, bypassed end, excluded opcodes ---
    # 2a. Forged loop bound: authentic `ldi r0, 7`, but certificate claims r0 <= 5 and 56 ticks
    forged_nodes = [
        (1, 0, 0, 1, 0, 0, 0, 13, 0, 56, 0, 56, 1, 1),
        (2, 0, 0, 0, 0, 5, 2, 2, 8, 8, 8, 8, 2, 2),
        (3, 0, 0, 0, 0, 5, 2, 1, 8, 7, 8, 7, 1, 3),
        (0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 3, 3),
    ]
    c2a = dict(
        base_cert,
        min_ticks=56,
        max_ticks=56,
        min_clk=tick_to_clk_min(52, 21, 56),
        max_clk=tick_to_clk_max(52, 21, 56),
        nodes=forged_nodes,
    )
    results.append(expect_cli_reject("forged_loop_bound", c2a, "CertError.invariantNotPreserved 0"))

    # 2b. Non-terminating loop: `jmp r0, bitloop [6]` (no decrement -> infinite loop when r0=7)
    src_nondec = src.replace("jmp r0--, bitloop          [6]", "jmp r0, bitloop            [6]", 1)
    assert src_nondec != src
    prog_nondec = asm.assemble(src_nondec)
    c2b = dict(base_cert, words=prog_nondec.relocate(0))
    results.append(expect_cli_reject("nonterminating_jmp_reg", c2b, "CertError.measureNotDecreasing 2"))

    # 2c. Non-terminating unconditional loop: `jmp bitloop [6]`
    src_uncond = src.replace("jmp r0--, bitloop          [6]", "jmp bitloop                [6]", 1)
    assert src_uncond != src
    prog_uncond = asm.assemble(src_uncond)
    c2c = dict(base_cert, words=prog_uncond.relocate(0))
    results.append(expect_cli_reject("nonterminating_jmp_uncond", c2c, "CertError.measureNotDecreasing 2"))

    # 2d. Flat / non-decreasing ranking measure on authentic `uart_tx` words
    flat_nodes = [
        (1, 0, 0, 1, 0, 0, 0, 17, 0, 72, 0, 72, 1, 1),
        (2, 0, 0, 0, 0, 7, 0, 10, 8, 8, 8, 8, 2, 2),
        (3, 0, 0, 0, 0, 7, 0, 9, 8, 7, 8, 7, 1, 3),
        (0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 3, 3),
    ]
    c2d = dict(base_cert, nodes=flat_nodes)
    results.append(expect_cli_reject("wrong_flat_measure", c2d, "CertError.measureNotDecreasing 2"))

    # 2e. Bypassed end: wrap_bottom = 1 so fallthrough from pc=3 skips pc=0 (`stop.enter`)
    c2e = dict(base_cert, wrap_bottom=1)
    results.append(expect_cli_reject("bypassed_end_wrap", c2e, "CertError.targetPcMismatch 2"))

    # 2f. Excluded table read `mov osr, [r0]`
    src_tbl = src.replace("out pins, 1", "mov osr, [r0]", 1)
    prog_tbl = asm.assemble(src_tbl)
    c2f = dict(base_cert, words=prog_tbl.relocate(0))
    results.append(expect_cli_reject("excluded_table_read", c2f, "CertError.unsupportedInstruction 2"))

    # 2g. Excluded `halt` instruction
    src_halt = src.replace("out pins, 1", "halt", 1)
    prog_halt = asm.assemble(src_halt)
    c2g = dict(base_cert, words=prog_halt.relocate(0))
    results.append(expect_cli_reject("excluded_halt", c2g, "CertError.unsupportedInstruction 2"))

    # 2h. Excluded `wait` instruction
    src_wait = src.replace("out pins, 1", "wait 1 pin 0", 1)
    prog_wait = asm.assemble(src_wait)
    c2h = dict(base_cert, words=prog_wait.relocate(0))
    results.append(expect_cli_reject("excluded_wait", c2h, "CertError.unsupportedInstruction 2"))

    # 2i. Wrong pin ownership (core 1 owns TX pin while core 0 executes)
    other_owner = uniform_owner_word(1)
    c2i = dict(base_cert, owner_lo=other_owner, owner_hi=other_owner)
    results.append(expect_cli_reject("tx_pin_not_owned", c2i, "CertError.txPinNotOwned"))

    # --- Category 3: Wrong divider phase/carry or off-by-1 clock bounds ---
    # 3a. Dropped fractional carry completely: 72 * 52 = 3744 instead of 3750
    c3a = dict(base_cert, min_clk=72 * 52, max_clk=72 * 52)
    results.append(expect_cli_reject("dropped_frac_carry", c3a, "CertError.clockBoundTooTight"))

    # 3b. Off-by-1 upper clock bound (ignores f0=255 carry: 3749 instead of 3750)
    c3b = dict(base_cert, max_clk=3749)
    results.append(expect_cli_reject("off_by_1_max_clk", c3b, "CertError.clockBoundTooTight"))

    # 3c. Off-by-1 lower clock bound (ignores f0=0 floor: 3750 instead of 3749)
    c3c = dict(base_cert, min_clk=3750)
    results.append(expect_cli_reject("off_by_1_min_clk", c3c, "CertError.clockBoundTooTight"))

    # 3d. Illegal divider divInt = 0
    c3d = dict(base_cert, div_int=0, div_frac=0, min_clk=0, max_clk=0)
    results.append(expect_cli_reject("illegal_div_int_zero", c3d, "CertError.invalidDivider"))

    # 3e. Illegal divider divFrac = 256
    c3e = dict(base_cert, div_frac=256)
    results.append(expect_cli_reject("illegal_div_frac_256", c3e, "CertError.invalidDivider"))

    # --- Category 4: Lean kernel proof-level mutations in disposable `/tmp` copies ---
    # 4a. 1-tick delay error directly in Lean's `uartTxWords` (delay 6 -> 5: 0x00318002 -> 0x00298002)
    results.append(
        expect_lean_mutation_reject(
            "lean_1tick_delay_error",
            "Wirelingo/UartTx.lean",
            "  [0x2e3a0000, 0x44380007, 0x18020001, 0x00318002 + coreIdx * 256]",
            "  [0x2e3a0000, 0x44380007, 0x18020001, 0x00298002 + coreIdx * 256]",
        )
    )

    # 4b. Dropped fractional carry ceiling term in Lean's `tickToClkMax`
    results.append(
        expect_lean_mutation_reject(
            "lean_dropped_divider_carry",
            "Wirelingo/DeadlineCert.lean",
            "  n * divInt + (n * divFrac + 255) / 256",
            "  n * divInt + (n * divFrac) / 256",
        )
    )

    # 4c. Admitted `sorry` in `uart_tx_frame_deadline` rejected under `-DwarningAsError=true`
    results.append(
        expect_lean_mutation_reject(
            "lean_admitted_sorry",
            "Wirelingo/UartTx.lean",
            "  cert_sound (uartTxCert coreIdx txPin divInt divFrac)\n"
            "    (uart_tx_cert_accepted coreIdx txPin divInt divFrac hc hp hdi1 hdi2 hdf)\n"
            "    s0 env henv t f0 hstart hdiv hf0 hregs",
            "  sorry",
            expected_substr="sorry",
        )
    )

    return results


def main() -> None:
    if not CERT_BIN.is_file():
        raise FileNotFoundError(
            f"missing compiled Lean checker {CERT_BIN}; run `lake build` first"
        )
    src, prog = verify_assembly_binding()
    accepted = verify_positive_certificates(prog)
    diff_summary = verify_differential_sim(prog)
    neg_results = verify_negative_controls(src, prog)

    report = {
        "result": "pass",
        "sources": {
            "firmware/uart_tx.pasm": sha256_file(UART_TX_PASM),
            "formal/lean/Wirelingo/DeadlineCert.lean": sha256_file(HERE / "Wirelingo/DeadlineCert.lean"),
            "formal/lean/Wirelingo/UartTx.lean": sha256_file(HERE / "Wirelingo/UartTx.lean"),
        },
        "uart_tx_words_hex": [f"0x{w:08x}" for w in prog.words],
        "positive_certs_accepted": accepted,
        "differential_sim": diff_summary,
        "negative_controls_rejected_count": len(neg_results),
        "negative_controls_rejected": neg_results,
    }
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
