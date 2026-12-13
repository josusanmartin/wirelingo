#!/usr/bin/env python3
"""Check every declared WAIT theorem's transitive Lean axiom dependencies."""
from pathlib import Path
import argparse
import re
import subprocess

HERE = Path(__file__).resolve().parent
ALLOWED = {"propext", "Classical.choice", "Quot.sound"}  # Standard Lean foundations.
BV_DECIDE_AXIOMS = {"Lean.ofReduceBool", "Lean.trustCompiler"}  # Verified LRAT reflection.


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", default="Wirelingo/Wait.lean")
    parser.add_argument("--audit", default="Audit.lean")
    parser.add_argument("--namespace", default="Wirelingo")
    parser.add_argument(
        "--allow-bv-decide",
        action="store_true",
        help="Permit Lean.ofReduceBool and Lean.trustCompiler for bv_decide LRAT reflection.",
    )
    args = parser.parse_args()
    allowed = ALLOWED | BV_DECIDE_AXIOMS if args.allow_bv_decide else ALLOWED
    result = subprocess.run(["lake", "env", "lean", "-DwarningAsError=true", args.audit],
                            cwd=HERE, text=True, capture_output=True, check=True, timeout=360)
    prefix = f"{args.namespace}." if args.namespace else ""
    declared = {prefix + name for name in
                re.findall(r"^theorem (\w+)", (HERE / args.source).read_text(), re.M)}
    audited = {}
    for name, dependencies in re.findall(
            r"'([^']+)' depends on axioms: \[([^\]]*)\]", result.stdout):
        axioms = {a.strip() for a in re.split(r",\s*", dependencies.strip()) if a.strip()}
        unexpected = axioms - allowed
        if unexpected:
            raise AssertionError(f"{name} uses unapproved axioms: {sorted(unexpected)}")
        audited[name] = axioms
    for name in re.findall(r"'([^']+)' does not depend on any axioms", result.stdout):
        audited[name] = set()
    if not declared or set(audited) != declared:
        raise AssertionError(f"audit coverage differs: declared={declared}, audited={set(audited)}")
    print(result.stdout, end="")
    if args.allow_bv_decide:
        n_std = sum(1 for ax in audited.values() if ax <= ALLOWED)
        n_bvd = len(audited) - n_std
        print(
            f"PASS: all {len(audited)} theorems audited "
            f"({n_std} standard foundations only, {n_bvd} with bv_decide LRAT reflection; 0 sorryAx)"
        )
    else:
        print(f"PASS: all {len(audited)} theorems audited; only standard Lean foundations")


if __name__ == "__main__":
    main()
