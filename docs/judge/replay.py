"""Replay an 8x4 demonstration on RTL or the hash-checked release netlist.

Runs at 20.834 ns (48.0 MHz). The 50.0 MHz (20.0 ns) slow-corner closure is
established separately by OpenSTA, the 83/83 extended functional GL suite, and
the timed slow-corner SDF suites (flow/gl_sdf_test.sh and bench/speed_challenge/).
Works from a full Git clone, a --depth 1 shallow clone, or a GitHub ZIP archive
(consistency-checking staged source and fixture files against the in-tree
docs/judge/source-manifest.json when Git history for SOURCE_REVISION is unavailable).
"""

import argparse
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import tempfile
from zipfile import BadZipFile, ZipFile

from sdf_identity import verify_sdf


HERE = Path(__file__).resolve().parent
SOURCE_REVISION = "56a770c9a97cf8201f364079b8a3938d8980b393"
SOURCE_MANIFEST = HERE / "source-manifest.json"
RELEASE_MANIFEST = "evidence/8x4-release-expected.json"
SNAPSHOT_ROOTS = (
    "src", "tools", "test", "firmware", RELEASE_MANIFEST,
    "flow/release_expected.py", "flow/build_manifest.py", "flow/sdf_prep.py",
)


@dataclass(frozen=True)
class Demo:
    directory: str
    module: str
    cases: tuple[str, ...]
    fixtures: tuple[str, ...]
    captures: tuple[str, ...]


DEMOS = {
    "pulse-teach": Demo(
        "pulse-teach", "pulse_demo", ("test_taught_pulse_exchange", "test_pulse_request_phases"),
        ("docs/pulse-teach/pulse_demo.py", "tools/pe/pulse_teach.py"),
        ("pulse_exchange.json", "pulse-a.hex", "pulse-b.hex", "pulse_phases.json"),
    ),
    "live-reload": Demo(
        "sent-fast", "live_reload_demo", ("test_live_reload_with_protocol_traffic",),
        ("docs/sent-fast/live_reload_demo.py", "docs/sent-fast/sent_fast_demo.py",
         "docs/sent-fast/sent_fast_rx.pasm"),
        ("reload_trace.json",),
    ),
    "i2c-autonomous": Demo(
        "i2c-autonomous", "replay_demo", ("test_i2c_autonomous_snapshot", "test_i2c_autonomous_recovery"),
        ("docs/i2c-autonomous/replay_demo.py", "docs/i2c-autonomous/image.py",
         "docs/i2c-autonomous/target.pasm", "docs/i2c-autonomous/recovery.py", "docs/i2c-autonomous/capture.hex",
         "docs/baseline-protocols/i2c_controller.py"),
        ("i2c_snapshot.json", "i2c_snapshot_capture.hex", "i2c_recovery.json"),
    ),
    "bmc8": Demo(
        "cold-bmc8", "bmc8_demo", ("test_bmc8_withheld_suite",),
        ("docs/cold-bmc8/bmc8_demo.py", "docs/cold-bmc8/oracle.py",
         "docs/cold-bmc8/load_bmc8.py", "docs/cold-bmc8/bmc8_rx.pasm",
         "docs/cold-bmc8/bmc8_tx.pasm"),
        ("bmc8_receipt.json",),
    ),
}


def _filtered_paths(paths: list[str]) -> list[str]:
    return [
        path for path in paths
        if path and not path.startswith("firmware/swd")
        and path not in ("tools/pe/swd.py", "test/model/test_swd.py")
    ]


def _git_has_revision(repository: Path, rev: str) -> bool:
    proc = subprocess.run(
        ["git", "-C", str(repository), "rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    return proc.returncode == 0


def write_source_manifest(repository: Path, rev: str) -> None:
    """Generate docs/judge/source-manifest.json for shallow-clone and ZIP replays."""
    git = ["git", "-C", str(repository)]
    files = _filtered_paths(
        subprocess.check_output(
            [*git, "ls-tree", "-rz", "--name-only", rev, "--", *SNAPSHOT_ROOTS],
            text=True,
        ).split("\0")
    )
    fixture_set = sorted({rel for d in DEMOS.values() for rel in d.fixtures})
    all_paths = sorted(set(files) | set(fixture_set))
    digests: dict[str, str] = {}
    for rel in all_paths:
        blob = subprocess.check_output([*git, "show", f"{rev}:{rel}"])
        digests[rel] = hashlib.sha256(blob).hexdigest()
    manifest = {
        "source_revision": rev,
        "snapshot_files": sorted(files),
        "sha256": digests,
    }
    SOURCE_MANIFEST.write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"Wrote {SOURCE_MANIFEST} ({len(digests)} files pinned to {rev[:12]}).")


def _snapshot_from_manifest(repository: Path, scratch: Path, output: Path, demo: Demo) -> Path:
    if not SOURCE_MANIFEST.is_file():
        raise ValueError(
            f"Git commit {SOURCE_REVISION[:7]} is not in {repository} (shallow clone or ZIP) "
            f"and {SOURCE_MANIFEST.name} is missing. Run from a full Git clone."
        )
    manifest = json.loads(SOURCE_MANIFEST.read_text())
    if manifest.get("source_revision") != SOURCE_REVISION:
        raise ValueError(
            f"{SOURCE_MANIFEST.name} revision {manifest.get('source_revision', '')[:7]} "
            f"does not match SOURCE_REVISION {SOURCE_REVISION[:7]}"
        )
    expected = manifest["sha256"]
    source = scratch / "source"
    source.mkdir()

    def copy_checked(rel: str, root: Path) -> bytes:
        src = root / rel
        if not src.is_file():
            raise ValueError(f"missing pinned file {rel} in {root}")
        data = src.read_bytes()
        digest = hashlib.sha256(data).hexdigest()
        exp = expected.get(rel)
        if exp is None:
            raise ValueError(f"file {rel} is absent from {SOURCE_MANIFEST.name}")
        if digest != exp:
            raise ValueError(f"digest mismatch for {rel} against pinned revision {SOURCE_REVISION[:7]}")
        target = source / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
        return data

    for rel in manifest["snapshot_files"]:
        copy_checked(rel, repository)

    receipt = []
    fixture_root = HERE.parents[1]
    for rel in demo.fixtures:
        data = copy_checked(rel, fixture_root)
        receipt.append(f"{hashlib.sha256(data).hexdigest()}  {Path(rel).name}")
    (output / "fixture-digests.txt").write_text("\n".join(receipt) + "\n")
    (output / "revision.txt").write_text(f"{SOURCE_REVISION} (consistency-checked via {SOURCE_MANIFEST.name})\n")
    return source


def snapshot(repository: Path, scratch: Path, output: Path, demo: Demo) -> Path:
    if not _git_has_revision(repository, SOURCE_REVISION):
        return _snapshot_from_manifest(repository, scratch, output, demo)

    git = ["git", "-C", str(repository)]
    files = _filtered_paths(
        subprocess.check_output(
            [*git, "ls-tree", "-rz", "--name-only", SOURCE_REVISION, "--", *SNAPSHOT_ROOTS],
            text=True,
        ).split("\0")
    )
    archive = scratch / "source.tar"
    subprocess.run([*git, "archive", f"--output={archive}", SOURCE_REVISION, "--", *files], check=True)
    source = scratch / "source"
    source.mkdir()
    subprocess.run(["tar", "-xf", archive, "-C", source], check=True)
    archive.unlink()

    receipt = []
    for relative in demo.fixtures:
        contents = (HERE.parents[1] / relative).read_bytes()
        expected_blob = subprocess.run(
            [*git, "show", f"{SOURCE_REVISION}:{relative}"],
            capture_output=True,
        )
        if expected_blob.returncode != 0:
            raise ValueError(f"fixture {relative} missing from pinned revision {SOURCE_REVISION[:7]}")
        if contents != expected_blob.stdout:
            raise ValueError(f"fixture digest mismatch for {relative} against pinned revision {SOURCE_REVISION[:7]}")
        target = source / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(contents)
        receipt.append(f"{hashlib.sha256(contents).hexdigest()}  {target.name}")
    (output / "fixture-digests.txt").write_text("\n".join(receipt) + "\n")
    (output / "revision.txt").write_text(SOURCE_REVISION + "\n")
    return source


def stage_artifact(artifact, source, scratch, output):
    release = scratch / "release"
    final = release / "runs/wokwi/final"
    netlist = final / "nl/release.nl.v"
    members = ((".gds", final / "gds/release.gds"), (".v", netlist))
    if artifact.is_dir():
        submission = artifact / "tt_submission"
        if not submission.is_dir():
            submission = artifact
        for suffix, target in members:
            matched = [path for path in submission.glob(f"*{suffix}") if path.is_file()]
            if len(matched) != 1:
                raise ValueError(f"expected one {suffix} file in the release directory")
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(matched[0], target)
    else:
        with ZipFile(artifact) as archive:
            for suffix, target in members:
                matched = [entry for entry in archive.infolist()
                           if PurePosixPath(entry.filename).parent == PurePosixPath("tt_submission")
                           and entry.filename.endswith(suffix)]
                if len(matched) != 1:
                    raise ValueError(f"expected one {suffix} file inside tt_submission/")
                target.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(matched[0]) as contents, target.open("wb") as copy:
                    shutil.copyfileobj(contents, copy)

    with (output / "identity.txt").open("w") as receipt:
        result = subprocess.run(
            [sys.executable, "flow/release_expected.py", os.path.relpath(release, source), RELEASE_MANIFEST],
            cwd=source, stdout=receipt, stderr=subprocess.STDOUT,
        )
    if result.returncode:
        detail = (output / "identity.txt").read_text().strip().splitlines()
        msg = detail[-1] if detail else "hash mismatch"
        raise ValueError(f"release artifact identity check failed: {msg}")
    return netlist


def stage_models(pdk, source, scratch, output):
    manifest = json.loads((HERE / "pdk-models.json").read_text())
    expected = manifest["sha256"]
    makefile = (source / "test/Makefile").read_text()
    models = re.findall(r"(?m)^VERILOG_SOURCES\s+\+=\s+\$\(PDK_ROOT\)/(\S+)\s*$", makefile)
    if sorted(models) != sorted(expected):
        raise ValueError("testbench PDK model list differs from the manifest")

    staged = scratch / "pdk"
    receipt = [f"IHP-Open-PDK reference {manifest['pdk_revision']}"]
    for path in models:
        contents = (pdk / path).read_bytes()
        actual = hashlib.sha256(contents).hexdigest()
        if actual != expected[path]:
            raise ValueError(f"PDK model digest mismatch for {path}")
        target = staged / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(contents)
        receipt.append(f"{actual}  {path}")
    (output / "pdk-identity.txt").write_text("\n".join(receipt) + "\n")
    return staged


def stage_delays(sdf, netlist, source, scratch, output, expected_corner="slow"):
    manifest = json.loads((HERE / "sdf-public.json").read_text())
    raw = sdf.read_bytes()
    corner, digest = verify_sdf(raw, manifest["sdf_sha256_without_date"])
    if expected_corner and corner != expected_corner:
        raise ValueError(f"SDF corner mismatch: expected {expected_corner}, got {corner}")
    (output / "sdf-identity.txt").write_text(f"{corner}-corner SDF without DATE: {digest}\n")
    original = scratch / "raw.sdf"
    original.write_bytes(raw)
    annotated, delays = scratch / "annotated.v", scratch / "annotate.sdf"
    with (output / "sdf-prep.log").open("w") as log:
        subprocess.run([sys.executable, source / "flow/sdf_prep.py", netlist, original, annotated, delays],
                       check=True, stdout=log, stderr=subprocess.STDOUT)
    return annotated, delays


def check_annotation(log, sdf):
    entry = f"sdf_annotate: {sdf} -> tb.user_project"
    starts = 0
    with log.open() as lines:
        for line in lines:
            if line.rstrip() == entry:
                starts += 1
            if (re.search(r"SDF (ERROR|WARNING)|VPI error|Could not insert|Cannot find", line)
                    and not re.search(r"annotate\.sdf:(9|11): Chosen value not defined", line)):
                raise ValueError(f"SDF annotation error (see {log.name})")
    if starts != 1:
        raise ValueError(f"SDF annotation entry missing or repeated (see {log.name})")


def replay(source, output, name, demo, netlist, pdk, sdf, seed=None, corner="slow"):
    test = source / "test"
    log = output / f"{name}.log"
    xml = f"{name}.xml"
    env = {**os.environ, "PWD": str(test), "PYTHONPATH": str(source / "docs" / demo.directory),
           "WIRELINGO_DEMO_DELAYED": "1" if sdf else "0"}
    if netlist:
        expected = json.loads((source / RELEASE_MANIFEST).read_text())
        env["BMC8_NETLIST_SHA256"] = expected.get("netlist_sha256", "")
        corner_names = {
            "slow": "nom_slow_1p08V_125C",
            "typ": "nom_typ_1p20V_25C",
            "fast": "nom_fast_1p32V_m40C",
        }
        env["BMC8_SDF_CORNER"] = corner_names.get(corner, corner) if sdf else "functional"
    if seed is not None:
        env["WIRELINGO_PULSE_SEED"] = str(seed)
    backend = ["GATES=no"]
    if netlist:
        backend = ["GATES=yes", "I2C_STRETCH=40", f"GATE_LEVEL_NETLIST={netlist}", f"PDK_ROOT={pdk}",
                   f"SDF={sdf or ''}", "SDF_MTM=typ", "TB_EXT_DELAY=4"]
    flags = ["TB=top", "SIM=icarus", "IMEM=sram", "FST=-none", *backend,
             "PE_NCORES=3", "PE_NBANKS=3", "PE_FIFO_LOG2=3", "PE_CLK_NS=20.834",
             f"COCOTB_TEST_MODULES={demo.module}", "COCOTB_TESTCASE=",
             ("COCOTB_TEST_FILTER=" + (rf"\.{demo.cases[0]}$" if len(demo.cases) == 1 else "")), f"COCOTB_RESULTS_FILE={xml}"]
    try:
        with log.open("w") as stream:
            subprocess.run(["make", *flags], cwd=test, env=env, check=True,
                           stdout=stream, stderr=subprocess.STDOUT)
    finally:
        if (test / xml).is_file():
            shutil.copyfile(test / xml, output / xml)
    if sdf:
        check_annotation(log, sdf)
    for case in demo.cases:
        subprocess.run([sys.executable, "check_results.py", xml, "1", case], cwd=test, check=True)
    for capture in demo.captures:
        shutil.copyfile(test / capture, output / capture)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--demo", choices=DEMOS, default="live-reload",
                        help="demonstration to run (default: live-reload)")
    parser.add_argument("--seed", type=lambda value: int(value, 0),
                        help="choose the pulse-teach training waveforms (decimal or 0x hex)")
    parser.add_argument("--source", type=Path,
                        help=f"Wirelingo checkout (full clone, shallow clone, or ZIP; pinned to {SOURCE_REVISION[:7]})")
    parser.add_argument("--rtl", action="store_true", help="run the pinned public RTL (48 MHz / 20.834 ns)")
    parser.add_argument("--release-artifact", type=Path,
                        help="tt_submission ZIP or extracted directory from the public GDS build")
    parser.add_argument("--pdk-root", type=Path, help="directory containing the hash-checked IHP models")
    parser.add_argument("--sdf", type=Path, help="hash-checked raw OpenSTA delay file")
    parser.add_argument("--corner", choices=("slow", "typ", "fast"), default="slow",
                        help="required SDF corner when --sdf is passed (default: slow)")
    parser.add_argument("--out", type=Path, help="new directory for logs, receipts and traces")
    parser.add_argument("--write-manifest", action="store_true",
                        help="maintainer helper: regenerate source-manifest.json from SOURCE_REVISION")
    args = parser.parse_args()

    if args.write_manifest:
        if not args.source:
            parser.error("--write-manifest requires --source")
        write_source_manifest(args.source, SOURCE_REVISION)
        return

    if not args.source or not args.out:
        parser.error("--source and --out are required")
    if args.seed is not None and args.demo != "pulse-teach":
        parser.error("--seed selects training waveforms for --demo pulse-teach")
    if args.rtl and any((args.release_artifact, args.pdk_root, args.sdf)):
        parser.error("--rtl cannot be combined with release inputs")
    if not args.rtl and (not args.release_artifact or not args.pdk_root):
        parser.error("provide --release-artifact and --pdk-root together, or select --rtl")

    demo = DEMOS[args.demo]
    output = args.out.resolve()
    created_out = False
    sim_started = False
    try:
        output.mkdir()
        created_out = True
        with tempfile.TemporaryDirectory(prefix="wirelingo-live-reload-") as directory:
            scratch = Path(directory)
            source = snapshot(args.source, scratch, output, demo)
            netlist = pdk = delays = None
            if not args.rtl:
                netlist = stage_artifact(args.release_artifact, source, scratch, output)
                pdk = stage_models(args.pdk_root, source, scratch, output)
                if args.sdf:
                    netlist, delays = stage_delays(args.sdf, netlist, source, scratch, output, args.corner)
            sim_started = True
            replay(source, output, args.demo, demo, netlist, pdk, delays, args.seed, args.corner)
    except (OSError, ValueError, BadZipFile, subprocess.CalledProcessError) as exc:
        # Clean up preflight-only output dirs so retries with fixed inputs don't hit FileExistsError;
        # keep output once simulation starts so simulation logs are preserved for diagnosis.
        if created_out and not sim_started:
            shutil.rmtree(output, ignore_errors=True)
        parser.exit(1, f"Replay failed: {exc}\n")
    mode = "RTL" if args.rtl else "Gate-level"
    print(f"{mode} {args.demo} replay passed (20.834 ns / 48 MHz). Results in {output}")


if __name__ == "__main__":
    main()
