#!/usr/bin/env python3
"""Wirelingo Frozen-Silicon Speed Challenge CLI runner & scorer.

Enforces the SHA-256 frozen-silicon hash lock before every Gate 1 / 2 / 3 run,
executes independent protocol decoding & integrity checks, checks Gate 3 SDF
annotation cleanliness (identical to flow/gl_sdf_test.sh), and updates
leaderboard.json and LEADERBOARD.md.

Usage:
  python3 bench/speed_challenge/bench_speed.py --list
  python3 bench/speed_challenge/bench_speed.py --challenger rmii_tx_100m --gate 1 --record
  python3 bench/speed_challenge/bench_speed.py --challenger T1 --gate 2 --record
  python3 bench/speed_challenge/bench_speed.py --challenger all --gate 3 --run-dir <run-dir> --record
"""
import argparse
import concurrent.futures
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

CHALLENGE_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = CHALLENGE_DIR.parents[1]
TOOLS_DIR = REPO_ROOT / "tools"
for p in (str(CHALLENGE_DIR), str(TOOLS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

from lock import sha256_file, verify_frozen_silicon, verify_gate3_artifacts, verify_run_dir_silicon  # noqa: E402
from metrics import BenchResult, GATE_LABELS, record_result, record_typ_result, render_markdown  # noqa: E402
from protocols import REGISTRY  # noqa: E402

PROJECT_SOURCES = [
    "project.v", "pe_chip.sv", "pe_core.sv", "pe_line.sv",
    "pe_fifos.sv", "pe_fifo.sv", "pe_cg.sv", "pe_imem.sv", "pe_hostport.sv",
]


def _find_oss_cad_bin() -> pathlib.Path | None:
    cand = pathlib.Path.home() / "tools" / "oss-cad-suite" / "bin"
    if (cand / "iverilog").is_file() and (cand / "vvp").is_file():
        return cand
    return None


def _find_cocotb_python() -> pathlib.Path:
    env_venv = os.environ.get("PROTOEMU_VENV")
    candidates = []
    if env_venv:
        candidates.append(pathlib.Path(env_venv) / "bin" / "python3")
    # Prefer oss-cad-suite's bundled tabbypy3 so libpython matches oss-cad-suite's vvp!
    oss = _find_oss_cad_bin()
    if oss is not None:
        candidates.append(oss / "tabbypy3")
    candidates += [
        pathlib.Path.home() / "dev" / "protoemu-ttihp27a-env" / "venv" / "bin" / "python3",
        REPO_ROOT / ".venv" / "bin" / "python3",
        pathlib.Path(sys.executable),
    ]
    for py in candidates:
        if not py.is_file():
            continue
        r = subprocess.run([str(py), "-c", "import cocotb"], capture_output=True)
        if r.returncode == 0:
            return py
    raise RuntimeError("Could not find a Python interpreter with cocotb installed (set PROTOEMU_VENV)")


def _find_pdk_root() -> pathlib.Path:
    candidates = []
    if os.environ.get("PDK_ROOT"):
        candidates.append(pathlib.Path(os.environ["PDK_ROOT"]))
    candidates += [
        pathlib.Path.home() / "dev" / "protoemu-ttihp27a-env" / "pdk",
        pathlib.Path.home() / "ttpdk",
    ]
    for d in candidates:
        if (d / "ihp-sg13cmos5l" / "libs.ref" / "sg13cmos5l_stdcell" / "verilog" / "sg13cmos5l_stdcell.v").is_file():
            return d
    raise RuntimeError("Could not find ihp-sg13cmos5l PDK Verilog models (set PDK_ROOT)")


def _find_run_dir(arg_run_dir: str | None) -> pathlib.Path:
    if arg_run_dir:
        return pathlib.Path(arg_run_dir).expanduser().resolve()
    if os.environ.get("PROTOEMU_RUN_DIR"):
        return pathlib.Path(os.environ["PROTOEMU_RUN_DIR"]).expanduser().resolve()
    base = pathlib.Path.home() / "dev" / "protoemu-ttihp27a-runs"
    for name in ("protoemu-exp-ttihp27a-rel1", "protoemu-exp-ttihp27a-cand1"):
        p = base / name
        if p.is_dir():
            return p
    raise RuntimeError("No Gate 3 run directory found. Pass --run-dir or set PROTOEMU_RUN_DIR.")


def _locate_netlist_and_sdf(run_dir: pathlib.Path, corner: str) -> tuple[pathlib.Path, pathlib.Path, str]:
    """Locate final post-layout netlist & SDF (with fallback to step 59/62 if final/ is still streaming out)."""
    final_nl = sorted((run_dir / "runs" / "wokwi" / "final" / "nl").glob("*.nl.v"))
    final_sdf = sorted((run_dir / "runs" / "wokwi" / "final" / "sdf").glob(f"nom_{corner}_*/*.sdf"))
    if len(final_nl) == 1 and len(final_sdf) == 1:
        corner_dir = final_sdf[0].parent.name
        return final_nl[0], final_sdf[0], corner_dir

    step_nl = sorted((run_dir / "runs" / "wokwi" / "59-openroad-fillinsertion").glob("*.nl.v"))
    step_sdf = sorted((run_dir / "runs" / "wokwi" / "62-openroad-stapostpnr").glob(f"nom_{corner}_*/*.sdf"))
    if len(step_nl) == 1 and len(step_sdf) == 1:
        corner_dir = step_sdf[0].parent.name
        return step_nl[0], step_sdf[0], corner_dir

    raise RuntimeError(f"Could not find post-layout netlist and nom_{corner}_* SDF in {run_dir}")


def _sim_env(cocotb_py: pathlib.Path) -> dict[str, str]:
    env = dict(os.environ)
    path_parts = []
    oss = _find_oss_cad_bin()
    if oss:
        path_parts.append(str(oss))
    path_parts.append(str(cocotb_py.parent))
    path_parts.append(env.get("PATH", ""))
    env["PATH"] = os.pathsep.join(path_parts)
    py_paths = [str(CHALLENGE_DIR), str(TOOLS_DIR), str(REPO_ROOT / "test")]
    if env.get("PYTHONPATH"):
        py_paths.append(env["PYTHONPATH"])
    env["PYTHONPATH"] = os.pathsep.join(py_paths)
    return env


def _cocotb_vpi_args(cocotb_py: pathlib.Path, env: dict[str, str]) -> tuple[str | None, str, dict[str, str]]:
    """Return (lib_dir_or_none, vpi_module_arg, extra_env) for Icarus Verilog cocotb VPI."""
    extra = {}
    r_entry_vpi = subprocess.run(
        [str(cocotb_py), "-m", "cocotb_tools.config", "--lib-entry", "vpi", "icarus"],
        env=env, capture_output=True, text=True,
    )
    if r_entry_vpi.returncode == 0 and r_entry_vpi.stdout.strip():
        vpi_mod = r_entry_vpi.stdout.strip()
        lib_dir = None
    else:
        lib_dir = subprocess.check_output(
            [str(cocotb_py), "-m", "cocotb_tools.config", "--lib-dir"],
            env=env, text=True,
        ).strip()
        vpi_mod = subprocess.check_output(
            [str(cocotb_py), "-m", "cocotb_tools.config", "--lib-name", "vpi", "icarus"],
            env=env, text=True,
        ).strip()

    r_pygpi = subprocess.run(
        [str(cocotb_py), "-m", "cocotb_tools.config", "--pygpi-entry-point"],
        env=env, capture_output=True, text=True,
    )
    if r_pygpi.returncode == 0 and r_pygpi.stdout.strip():
        r_libpy = subprocess.run(
            [str(cocotb_py), "-m", "cocotb_tools.config", "--libpython"],
            env=env, capture_output=True, text=True,
        )
        if r_libpy.returncode == 0 and r_libpy.stdout.strip():
            libpy = r_libpy.stdout.strip()
        else:
            libpy = subprocess.check_output(
                [str(cocotb_py), "-c", "import find_libpython; print(find_libpython.find_libpython())"],
                env=env, text=True,
            ).strip()
        extra["LIBPYTHON_LOC"] = libpy
        extra["GPI_USERS"] = f"{libpy};{r_pygpi.stdout.strip()}"
    return lib_dir, vpi_mod, extra


def _build_gate2_vvp(env: dict[str, str]) -> pathlib.Path:
    build_dir = REPO_ROOT / "test" / "sim_build" / "speed_challenge_g2"
    build_dir.mkdir(parents=True, exist_ok=True)
    vvp_path = build_dir / "sim.vvp"
    stamp = build_dir / "stamp.txt"
    tb = CHALLENGE_DIR / "tb_speed.v"
    sram = REPO_ROOT / "test" / "sram_model.v"
    src_files = [REPO_ROOT / "src" / f for f in PROJECT_SOURCES]
    key = "|".join(f"{p.name}:{sha256_file(p)[:12]}" for p in [tb, sram, *src_files])
    if vvp_path.is_file() and stamp.is_file() and stamp.read_text().strip() == key:
        return vvp_path
    cmd = [
        "iverilog", "-g2012", "-o", str(vvp_path),
        "-I", str(REPO_ROOT / "src"),
        "-DPE_NCORES=3", "-DPE_NBANKS=3", "-DPE_FIFO_LOG2=3",
        str(tb), str(sram), *[str(p) for p in src_files],
    ]
    subprocess.run(cmd, env=env, check=True)
    stamp.write_text(key + "\n")
    return vvp_path


def _gate3_cache_valid(
    stamp: pathlib.Path, cache_key: str, vvp_path: pathlib.Path, nl_out: pathlib.Path, sdf_out: pathlib.Path
) -> bool:
    """Verify stamp AND re-hash all 3 cached Gate 3 build artifacts (vvp, prepared netlist, annotate.sdf)."""
    if not (stamp.is_file() and vvp_path.is_file() and nl_out.is_file() and sdf_out.is_file()):
        return False
    lines = stamp.read_text().strip().splitlines()
    if len(lines) != 4 or lines[0] != cache_key:
        return False
    return (
        sha256_file(vvp_path) == lines[1]
        and sha256_file(nl_out) == lines[2]
        and sha256_file(sdf_out) == lines[3]
    )


def _build_gate3_vvp(
    run_dir: pathlib.Path, corner: str, env: dict[str, str], ext_delay: int = 4,
) -> tuple[pathlib.Path, pathlib.Path, str, dict]:
    """Authenticate release netlist/SDF/PDK, run flow/sdf_prep.py, and compile Gate 3 vvp."""
    nl_in, sdf_in, corner_name = _locate_netlist_and_sdf(run_dir, corner)
    pdk = _find_pdk_root()
    # ALWAYS authenticate full release netlist, normalized SDF corner, and all 5 PDK models
    # BEFORE consulting or populating any compiled cache!
    auth = verify_gate3_artifacts(nl_in, sdf_in, corner, pdk)
    nl_sha = auth["netlist_sha256"]
    sdf_norm_sha = auth["sdf_sha256_without_date"]
    pdk_key = "_".join(v[:12] for _, v in sorted(auth["pdk_digests"].items()))
    prep_sha = sha256_file(REPO_ROOT / "flow" / "sdf_prep.py")[:12]
    tb_sha = sha256_file(CHALLENGE_DIR / "tb_speed.v")[:12]
    cache_key = f"{nl_sha}_{sdf_norm_sha}_{pdk_key}_{prep_sha}_{tb_sha}_d{ext_delay}"
    suffix = "" if ext_delay == 4 else f"_d{ext_delay}"
    build_dir = REPO_ROOT / "test" / "sim_build" / f"speed_challenge_g3_{corner}_{nl_sha[:10]}{suffix}"
    build_dir.mkdir(parents=True, exist_ok=True)
    vvp_path = build_dir / "sim.vvp"
    nl_out = build_dir / "netlist.v"
    sdf_out = build_dir / "annotate.sdf"
    stamp = build_dir / "stamp.txt"
    if _gate3_cache_valid(stamp, cache_key, vvp_path, nl_out, sdf_out):
        return vvp_path, sdf_out, corner_name, auth

    print(f"[G3] Preparing SDF via flow/sdf_prep.py ({corner_name}, netlist {nl_sha[:16]})...", flush=True)
    t0 = time.monotonic()
    r = subprocess.run(
        [sys.executable, str(REPO_ROOT / "flow" / "sdf_prep.py"), str(nl_in), str(sdf_in), str(nl_out), str(sdf_out)],
        capture_output=True, text=True, check=True,
    )
    print(f"[G3] {r.stdout.strip()} ({time.monotonic() - t0:.1f}s)", flush=True)

    pdk_files = auth["pdk_files"]
    print(f"[G3] Compiling SDF gate-level vvp ({vvp_path.name}, TB_EXT_DELAY={ext_delay})...", flush=True)
    t1 = time.monotonic()
    cmd = [
        "iverilog", "-g2012", "-DGL_TEST", "-DSIM",
        "-gspecify", "-ginterconnect", "-T", "typ",
        f"-DTB_EXT_DELAY={ext_delay}",
        "-s", "tb", "-s", "sdf_annotate",
        "-o", str(vvp_path),
        str(CHALLENGE_DIR / "tb_speed.v"),
        str(REPO_ROOT / "test" / "sdf_annotate.v"),
        *[str(p) for p in pdk_files],
        str(nl_out),
    ]
    subprocess.run(cmd, env=env, check=True)
    stamp.write_text("\n".join([
        cache_key,
        sha256_file(vvp_path),
        sha256_file(nl_out),
        sha256_file(sdf_out),
    ]) + "\n")
    print(f"[G3] Compiled in {time.monotonic() - t1:.1f}s", flush=True)
    return vvp_path, sdf_out, corner_name, auth


def _check_sdf_log(log_text: str, sdf_out: pathlib.Path) -> None:
    expected = f"sdf_annotate: {sdf_out}"
    if expected not in log_text:
        raise RuntimeError(f"Gate 3 verification failed: $sdf_annotate did not run (missing '{expected}')")
    bad = []
    for line in log_text.splitlines():
        if re.search(r"SDF (ERROR|WARNING)|VPI error|Could not insert|Cannot find", line):
            if re.search(r"annotate\.sdf:(9|11): Chosen value not defined", line):
                continue
            bad.append(line)
    if bad:
        raise RuntimeError("Gate 3 SDF annotation errors:\n  " + "\n  ".join(bad[:10]))


def run_batch(
    cids: list[str],
    gate: int,
    clk_ns: float,
    sck_ns: float,
    vvp_path: pathlib.Path | None,
    sdf_out: pathlib.Path | None,
    corner_name: str,
    g3_auth: dict | None,
    corner: str,
    dump_waves: bool,
    keep_logs_dir: pathlib.Path | None,
    cocotb_py: pathlib.Path | None,
    env: dict[str, str] | None,
    vpi_info: tuple | None,
) -> list[dict]:
    nl_sha = g3_auth["netlist_sha256"] if g3_auth else ""
    sdf_norm_sha = g3_auth["sdf_sha256_without_date"] if g3_auth else ""
    pdk_rev = g3_auth["pdk_revision"] if g3_auth else ""
    if gate == 1:
        outs = []
        for cid in cids:
            t0 = time.monotonic()
            res = REGISTRY[cid]["run_model"]()
            res["gate_num"] = 1
            res["highest_gate"] = GATE_LABELS[1]
            res["sdf_corner"] = "none"
            res["netlist_sha256"] = ""
            res["sdf_sha256_without_date"] = ""
            res["pdk_revision"] = ""
            res["clock_period_ns"] = 20.0
            res["repro_cmd"] = f"python3 bench/speed_challenge/bench_speed.py --challenger {cid} --gate 1"
            out = BenchResult(**res).to_dict()
            print(
                f"[PASS][G1] {cid:24s} wire={out['wire_mbps']:6.1f} Mbit/s "
                f"payload={out['payload_mbps']:6.1f} Mbit/s host={out['sustained_host_mbps']:5.1f} Mbit/s "
                f"({out['verified_frames']}f/{out['verified_bytes']}B, {time.monotonic() - t0:.2f}s)",
                flush=True,
            )
            outs.append(out)
        return outs

    assert vvp_path is not None and cocotb_py is not None and env is not None and vpi_info is not None
    lib_dir, vpi_mod, vpi_env = vpi_info
    t0 = time.monotonic()
    label = ",".join(cids)
    with tempfile.TemporaryDirectory(prefix=f"speed_g{gate}_{cids[0]}_") as tmp:
        tmp_path = pathlib.Path(tmp)
        res_json = tmp_path / "result.json"
        results_xml = tmp_path / "results.xml"
        sim_log = tmp_path / "sim.log"

        run_env = dict(env)
        run_env.update(vpi_env)
        run_env.update({
            "COCOTB_TEST_MODULES": "cocotb_runner",
            "COCOTB_TOPLEVEL": "tb",
            "COCOTB_RESULTS_FILE": str(results_xml),
            "PYGPI_PYTHON_BIN": str(cocotb_py),
            "SPEED_CHALLENGER": label,
            "SPEED_RESULT_JSON": str(res_json),
            "SPEED_GATE": str(gate),
            "SPEED_SDF_CORNER": corner_name,
            "SPEED_NETLIST_SHA": nl_sha,
            "PE_CLK_NS": f"{clk_ns:.6g}",
            "SPEED_HOST_SCK_NS": f"{sck_ns:.6g}",
        })
        cmd = ["vvp"]
        if lib_dir:
            cmd += ["-M", lib_dir]
        cmd += ["-m", vpi_mod, str(vvp_path)]
        if sdf_out is not None:
            cmd.append(f"+SDF_FILE={sdf_out}")
        if dump_waves:
            wave_path = REPO_ROOT / "test" / "sim_build" / f"speed_g{gate}_{cids[0]}.fst"
            cmd += ["+DUMP_WAVES", f"+DUMP_FILE={wave_path}", "-fst"]

        proc = subprocess.run(cmd, env=run_env, capture_output=True, text=True)
        full_log = proc.stdout + "\n" + proc.stderr
        sim_log.write_text(full_log)

        if keep_logs_dir is not None:
            keep_logs_dir.mkdir(parents=True, exist_ok=True)
            tag = f"g{gate}_{corner}_{clk_ns:g}ns_{cids[0]}"
            (keep_logs_dir / f"{tag}.log").write_text(full_log)
            if results_xml.is_file():
                (keep_logs_dir / f"{tag}.xml").write_text(results_xml.read_text())
            if res_json.is_file():
                (keep_logs_dir / f"{tag}.json").write_text(res_json.read_text())

        if gate == 3 and sdf_out is not None:
            _check_sdf_log(full_log, sdf_out)

        if proc.returncode != 0 or not res_json.is_file() or (
            results_xml.is_file() and "<failure" in results_xml.read_text()
        ):
            tail = "\n".join(full_log.splitlines()[-40:])
            raise RuntimeError(
                f"[FAIL][G{gate}] {label} failed (rc={proc.returncode}):\n{tail}"
            )

        raw_map = json.loads(res_json.read_text())
        wall_s = time.monotonic() - t0
        outs = []
        for cid in cids:
            res = raw_map[cid]
            sim_s = res.pop("_sim_seconds", wall_s)
            res["gate_num"] = gate
            is_official_50_slow = abs(clk_ns - 20.0) < 1e-6 and (gate != 3 or corner == "slow")
            res["highest_gate"] = (
                GATE_LABELS[gate] if is_official_50_slow else f"G{gate}: {1000.0/clk_ns:.2f} MHz ({corner_name})"
            )
            res["sdf_corner"] = corner_name
            res["netlist_sha256"] = nl_sha
            res["sdf_sha256_without_date"] = sdf_norm_sha
            res["pdk_revision"] = pdk_rev
            res["clock_period_ns"] = clk_ns
            clk_flag = "" if abs(clk_ns - 20.0) < 1e-6 else f" --clk-ns {clk_ns:g}"
            sck_flag = "" if abs(sck_ns - clk_ns) < 1e-6 else f" --sck-ns {sck_ns:g}"
            if gate == 2:
                res["repro_cmd"] = f"python3 bench/speed_challenge/bench_speed.py --challenger {cid} --gate 2{clk_flag}{sck_flag}"
            else:
                res["repro_cmd"] = (
                    f"python3 bench/speed_challenge/bench_speed.py --challenger {cid} "
                    f"--gate 3 --corner {corner}{clk_flag}{sck_flag} --run-dir <ttihp27a-run-dir>"
                )
            out = BenchResult(**res).to_dict()
            print(
                f"[PASS][G{gate}] {cid:24s} wire={out['wire_mbps']:6.1f} Mbit/s "
                f"payload={out['payload_mbps']:6.1f} Mbit/s host={out['sustained_host_mbps']:5.1f} Mbit/s "
                f"({out['verified_frames']}f/{out['verified_bytes']}B, sim={sim_s:.1f}s, batch_wall={wall_s:.1f}s)",
                flush=True,
            )
            outs.append(out)
        return outs


def resolve_targets(spec: str) -> list[str]:
    if spec == "all":
        return list(REGISTRY.keys())
    if spec in ("T1", "T2", "T3", "T4", "T5"):
        return [k for k, v in REGISTRY.items() if v["tier"] == spec]
    targets = [s.strip() for s in spec.split(",") if s.strip()]
    for t in targets:
        if t not in REGISTRY:
            raise SystemExit(f"Unknown challenger '{t}'. Use --list to see available challengers.")
    return targets


def main():
    ap = argparse.ArgumentParser(description="Wirelingo Frozen-Silicon Speed Challenge Runner")
    ap.add_argument("--list", action="store_true", help="List available challengers")
    ap.add_argument("--challenger", default="all", help="Challenger id, comma list, tier (T1..T5), or 'all'")
    ap.add_argument("--gate", type=int, choices=(1, 2, 3), default=1, help="Verification gate (1=model, 2=RTL, 3=SDF)")
    ap.add_argument("--run-dir", default=None, help="Gate 3 ttihp27a hardened run directory")
    ap.add_argument("--corner", default="slow", choices=("slow", "typ", "fast"), help="Gate 3 SDF corner")
    ap.add_argument("--clk-ns", type=float, default=20.0, help="Clock period in ns (20.0 = 50.0 MHz official)")
    ap.add_argument("--sck-ns", type=float, default=None, help="Host QSPI SCK period in ns (default: same as --clk-ns)")
    ap.add_argument("--ext-delay", type=int, default=4, help="Gate 3 TB_EXT_DELAY in ns (default: 4)")
    ap.add_argument("--allow-untimed-clk", action="store_true", help="Allow non-20 ns clock on untimed Gate 2 RTL")
    ap.add_argument("--record", action="store_true", help="Record verified results into leaderboard.json & LEADERBOARD.md")
    ap.add_argument("--dump-waves", action="store_true", help="Dump FST waveforms (Gate 2/3 debug)")
    ap.add_argument("--keep-logs", type=pathlib.Path, default=None, help="Directory to retain Gate 2/3 sim logs & XMLs")
    ap.add_argument("--jobs", type=int, default=1, help="Number of parallel simulator processes")
    ap.add_argument("--batch-size", type=int, default=1, help="Challengers per vvp invocation (amortizes Gate 3 $sdf_annotate)")
    ap.add_argument("--out-json", default=None, help="Optional path to write list of verified result dicts")
    args = ap.parse_args()

    if args.gate == 2 and abs(args.clk_ns - 20.0) > 1e-6 and not args.allow_untimed_clk:
        raise SystemExit(
            "Refusing non-20 ns --clk-ns on untimed Gate 2 RTL (untimed RTL scales arbitrarily). "
            "Use Gate 3 SDF for timing characterization, or pass --allow-untimed-clk."
        )
    sck_ns = args.clk_ns if args.sck_ns is None else args.sck_ns

    # ALWAYS verify frozen silicon hash lock first!
    manifest = verify_frozen_silicon()

    if args.list:
        print(f"Frozen silicon verified ({len(manifest['files'])} files, 50.0 MHz 3-core ttihp27a).")
        for k, v in REGISTRY.items():
            print(f"  [{v['tier']}] {k:24s} — {v['title']}")
        return

    targets = resolve_targets(args.challenger)

    # Pre-compile simulator artifact ONCE before fanning out threads
    vvp_path = sdf_out = cocotb_py = env = vpi_info = None
    corner_name = "none"
    g3_auth = None
    if args.gate >= 2:
        cocotb_py = _find_cocotb_python()
        env = _sim_env(cocotb_py)
        vpi_info = _cocotb_vpi_args(cocotb_py, env)
        if args.gate == 2:
            vvp_path = _build_gate2_vvp(env)
        else:
            run_dir = _find_run_dir(args.run_dir)
            verify_run_dir_silicon(run_dir)
            vvp_path, sdf_out, corner_name, g3_auth = _build_gate3_vvp(
                run_dir, args.corner, env, ext_delay=args.ext_delay
            )

    bsize = max(1, args.batch_size)
    batches = [targets[i:i + bsize] for i in range(0, len(targets), bsize)]
    rec_lock = threading.Lock()
    results = []
    if args.record and args.gate == 3:
        if args.ext_delay != 4:
            raise SystemExit("Refusing --record with non-default --ext-delay (standard signoff uses --ext-delay 4).")
        if args.corner == "slow" and args.sck_ns is not None and abs(args.sck_ns - 20.0) > 1e-6:
            raise SystemExit("Refusing --record on slow corner with non-standard --sck-ns.")
    should_record_main = args.record and abs(args.clk_ns - 20.0) < 1e-6 and (args.gate != 3 or args.corner == "slow")
    should_record_typ = args.record and args.gate == 3 and args.corner == "typ"

    def _exec(batch):
        outs = run_batch(
            batch, args.gate, args.clk_ns, sck_ns, vvp_path, sdf_out, corner_name, g3_auth,
            args.corner, args.dump_waves, args.keep_logs, cocotb_py, env, vpi_info,
        )
        if should_record_main or should_record_typ:
            with rec_lock:
                for o in outs:
                    if should_record_main:
                        record_result(o)
                    elif should_record_typ:
                        record_typ_result(o)
        return outs

    if args.jobs <= 1 or len(batches) <= 1:
        for b in batches:
            results.extend(_exec(b))
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futs = [pool.submit(_exec, b) for b in batches]
            for fut in concurrent.futures.as_completed(futs):
                results.extend(fut.result())

    if args.out_json:
        out_p = pathlib.Path(args.out_json)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(results, indent=2) + "\n")

    if (should_record_main or should_record_typ) and results:
        render_markdown()
        print(f"Updated leaderboard.json & LEADERBOARD.md ({len(results)} run(s) recorded).")


if __name__ == "__main__":
    main()
