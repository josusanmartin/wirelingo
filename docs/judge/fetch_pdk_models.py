"""Fetch the five public IHP Verilog models used by the judge simulations."""

import argparse
import hashlib
import json
from pathlib import Path
from urllib.request import urlopen


UPSTREAM = "https://raw.githubusercontent.com/IHP-GmbH/IHP-Open-PDK/"
MANIFEST = Path(__file__).with_name("pdk-models.json")


def fetch(output):
    manifest = json.loads(MANIFEST.read_text())
    upstream = UPSTREAM + manifest["pdk_revision"] + "/"
    models = {}
    for path, expected in manifest["sha256"].items():
        source = manifest["upstream_paths"].get(path, path)
        with urlopen(upstream + source, timeout=30) as response:
            contents = response.read()
        if hashlib.sha256(contents).hexdigest() != expected:
            raise ValueError(f"upstream PDK model digest mismatch for {path}")
        models[path] = contents

    output.mkdir(parents=True)
    for path, contents in models.items():
        model = output / path
        model.parent.mkdir(parents=True, exist_ok=True)
        model.write_bytes(contents)
    return len(models)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="new directory to use as --pdk-root")
    args = parser.parse_args()
    try:
        count = fetch(args.out)
    except (OSError, ValueError) as error:
        parser.exit(1, f"PDK model download failed: {error}\n")
    print(f"Fetched {count} IHP Verilog models, each matching its SHA-256, in {args.out}")


if __name__ == "__main__":
    main()
