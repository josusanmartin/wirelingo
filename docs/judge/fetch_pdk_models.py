"""Fetch the five public IHP Verilog models used by the judge simulations."""

import argparse
import hashlib
import json
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen


UPSTREAM = "https://raw.githubusercontent.com/IHP-GmbH/IHP-Open-PDK/"
CONTENTS = "https://api.github.com/repos/IHP-GmbH/IHP-Open-PDK/contents/"
MANIFEST = Path(__file__).with_name("pdk-models.json")


def _download(revision, source):
    try:
        with urlopen(f"{UPSTREAM}{revision}/{source}", timeout=30) as response:
            return response.read()
    except HTTPError as error:
        if error.code not in (500, 502, 503, 504):
            raise
        error.close()

    # A raw CDN error can affect a single file. Request the identical Git
    # object via the Contents API and use the same digest check for both paths.
    request = Request(f"{CONTENTS}{source}?ref={revision}",
                      headers={"Accept": "application/vnd.github.raw+json"})
    with urlopen(request, timeout=30) as response:
        return response.read()


def fetch(output):
    manifest = json.loads(MANIFEST.read_text())
    models = {}
    for path, expected in manifest["sha256"].items():
        source = manifest["upstream_paths"].get(path, path)
        contents = _download(manifest["pdk_revision"], source)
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
