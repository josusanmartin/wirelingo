"""Run a reference or edited PASM file against its real model test in a disposable tree."""

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from examples import EXAMPLES

ROOT = Path(__file__).resolve().parents[2]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("name", choices=["all"] + [e[0] for e in EXAMPLES])
    p.add_argument("edit", nargs="?", type=Path)
    args = p.parse_args()
    if args.edit and args.name == "all":
        p.error("Select one program for a replacement file.")
    if not __debug__:
        p.error("Run with Python assertions enabled.")
    with tempfile.TemporaryDirectory(prefix="wirelingo-") as td:
        dest = Path(td)
        for folder in ("tools", "test/model", "firmware"):
            shutil.copytree(
                ROOT / folder,
                dest / folder,
                ignore=shutil.ignore_patterns("__pycache__", ".pytest_cache"),
            )
        env = dict(
            os.environ,
            PYTHONPATH=str(dest / "tools"),
            PYTHONDONTWRITEBYTECODE="1",
            PYTEST_DISABLE_PLUGIN_AUTOLOAD="1",
            PYTEST_ADDOPTS="",
        )
        tests = []
        for name, _, _, test, *rest in EXAMPLES:
            if args.name not in ("all", name):
                continue
            file = dest / "firmware" / (name + ".pasm")
            if args.edit:
                shutil.copyfile(args.edit, file)
            print(name, hashlib.sha256(file.read_bytes()).hexdigest(), flush=True)
            mod, case = test.split("::")
            tests.append("test/model/test_" + mod + ".py::" + case)
        subprocess.run(
            [sys.executable, "-m", "pytest", "-q", "-p", "no:cacheprovider", *tests],
            cwd=dest,
            env=env,
            check=True,
        )


if __name__ == "__main__":
    main()
