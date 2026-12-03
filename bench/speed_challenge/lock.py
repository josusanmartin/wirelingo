"""SHA-256 hash-lock enforcement for frozen Wirelingo silicon and Gate 3 artifacts."""
import hashlib
import json
import pathlib
import sys

CHALLENGE_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = CHALLENGE_DIR.parents[1]
MANIFEST_PATH = CHALLENGE_DIR / "frozen_silicon.json"
RELEASE_EXPECTED_PATH = REPO_ROOT / "evidence" / "8x4-release-expected.json"
SDF_MANIFEST_PATH = REPO_ROOT / "docs" / "judge" / "sdf-public.json"
PDK_MANIFEST_PATH = REPO_ROOT / "docs" / "judge" / "pdk-models.json"


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def load_manifest() -> dict:
    return json.loads(MANIFEST_PATH.read_text())


def verify_frozen_silicon(root: pathlib.Path = REPO_ROOT, label: str = "worktree") -> dict:
    """Verify every frozen src/ file matches frozen_silicon.json byte-for-byte.
    Raises RuntimeError on any mismatch or missing file.
    """
    manifest = load_manifest()
    mismatches = []
    for rel, expected in manifest["files"].items():
        p = root / rel
        if not p.is_file():
            mismatches.append(f"MISSING {label}/{rel}")
            continue
        actual = sha256_file(p)
        if actual != expected:
            mismatches.append(f"MODIFIED {label}/{rel}: expected {expected[:16]}..., got {actual[:16]}...")
    if mismatches:
        raise RuntimeError(
            "FROZEN SILICON HASH-LOCK VIOLATION! Refusing to score:\n  " + "\n  ".join(mismatches)
        )
    return manifest


def _strip_formal(text: str) -> str:
    """Strip `ifdef FORMAL ... `endif blocks (non-synthesized formal assertions)."""
    out = []
    depth = 0
    for line in text.splitlines(keepends=True):
        s = line.strip()
        if s.startswith("`ifdef FORMAL"):
            depth += 1
            continue
        if depth > 0:
            if s.startswith("`ifdef") or s.startswith("`ifndef"):
                depth += 1
            elif s.startswith("`endif"):
                depth -= 1
            continue
        out.append(line)
    return "".join(out)


def verify_run_dir_silicon(run_dir: pathlib.Path) -> None:
    """Verify the Gate 3 run directory carries src/ matching all frozen silicon files."""
    src_dir = run_dir / "src"
    if not src_dir.is_dir():
        raise RuntimeError(
            f"GATE 3 RUN-DIR SILICON MISMATCH! Missing required source directory: {src_dir}"
        )
    manifest = load_manifest()
    mismatches = []
    for rel in manifest["files"]:
        a = REPO_ROOT / rel
        b = run_dir / rel
        if not b.is_file():
            mismatches.append(f"MISSING run-dir/{rel}")
            continue
        if sha256_file(a) == sha256_file(b):
            continue
        if rel.endswith((".v", ".sv")) and _strip_formal(a.read_text()) == _strip_formal(b.read_text()):
            continue
        mismatches.append(f"SYNTHESIZED RTL MISMATCH run-dir/{rel}")
    if mismatches:
        raise RuntimeError(
            "GATE 3 RUN-DIR SILICON MISMATCH! Refusing to score:\n  " + "\n  ".join(mismatches)
        )


def verify_gate3_artifacts(
    nl_path: pathlib.Path,
    sdf_path: pathlib.Path,
    corner: str,
    pdk_root: pathlib.Path,
    *,
    expected_manifest: pathlib.Path = RELEASE_EXPECTED_PATH,
    sdf_manifest: pathlib.Path = SDF_MANIFEST_PATH,
    pdk_manifest: pathlib.Path = PDK_MANIFEST_PATH,
) -> dict:
    """Authenticate Gate 3 netlist, normalized SDF corner, and all 5 PDK models.

    Must run BEFORE using or populating any compiled simulation cache so no
    unverified netlist, mismatched corner, or altered PDK model can be scored.
    """
    judge_dir = str(REPO_ROOT / "docs" / "judge")
    if judge_dir not in sys.path:
        sys.path.insert(0, judge_dir)
    from sdf_identity import verify_sdf  # noqa: E402

    # 1. Authenticate full 64-hex release netlist SHA-256
    exp = json.loads(expected_manifest.read_text())
    expected_nl = exp["netlist_sha256"]
    actual_nl = sha256_file(nl_path)
    if actual_nl != expected_nl:
        raise RuntimeError(
            f"GATE 3 NETLIST MISMATCH! Expected {expected_nl}, got {actual_nl} ({nl_path})"
        )

    # 2. Authenticate date-normalized SDF digest AND verify detected corner matches requested corner
    sdf_m = json.loads(sdf_manifest.read_text())
    try:
        detected_corner, sdf_norm_sha = verify_sdf(sdf_path.read_bytes(), sdf_m["sdf_sha256_without_date"])
    except ValueError as exc:
        raise RuntimeError(f"GATE 3 SDF AUTHENTICATION FAILED! {exc} ({sdf_path})") from exc
    if detected_corner != corner:
        raise RuntimeError(
            f"GATE 3 SDF CORNER MISMATCH! Requested '{corner}', but {sdf_path} matches '{detected_corner}'"
        )

    # 3. Authenticate all 5 IHP SG13CMOS5L PDK Verilog models
    pdk_m = json.loads(pdk_manifest.read_text())
    pdk_paths = []
    pdk_digests = {}
    for rel, exp_sha in pdk_m["sha256"].items():
        p = pdk_root / rel
        if not p.is_file():
            raise RuntimeError(f"GATE 3 PDK MODEL MISSING! {p}")
        got = sha256_file(p)
        if got != exp_sha:
            raise RuntimeError(
                f"GATE 3 PDK MODEL MISMATCH for {rel}! Expected {exp_sha}, got {got}"
            )
        pdk_paths.append(p)
        pdk_digests[rel] = got

    return {
        "netlist_sha256": actual_nl,
        "sdf_corner": detected_corner,
        "sdf_sha256_without_date": sdf_norm_sha,
        "pdk_revision": pdk_m["pdk_revision"],
        "pdk_files": pdk_paths,
        "pdk_digests": pdk_digests,
    }
