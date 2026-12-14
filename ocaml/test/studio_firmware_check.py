"""Full-corpus Browser Studio JS assembler parity against Python pe.asm.

Assembles all 95 firmware/*.pasm files across every valid define set in
test/model/test_firmware_words.py and checks raw words, relocated words at
bases 0/256/512, wrap bounds, and labels against web/studio/wirelingo_core.js.

Run from repository root:
    python3 ocaml/test/studio_firmware_check.py
"""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "tools"), str(ROOT / "test/model")]
import test_firmware_words as corpus  # noqa: E402
from pe import asm  # noqa: E402

RUNNER = r"""
const fs = require("node:fs");
const path = require("node:path");
require(path.resolve(process.argv[1]));
const cases = JSON.parse(fs.readFileSync(0, "utf8"));
const results = [];
for (const item of cases) {
  const a = WirelingoCore.studio.assemble(item.text, JSON.stringify(item.defines), item.base);
  results.push({
    ok: a.ok,
    name: a.name,
    words: a.wordsHex,
    relocated: a.relocatedHex,
    wrap: [a.wrapBottom, a.wrapTop],
    labels: a.labels,
    errors: a.errors,
  });
}
process.stdout.write(JSON.stringify(results));
"""


def hexes(words):
    return [f"{w:08x}" for w in words]


def fragments(text):
    rows = text.splitlines(keepends=True)
    start = [idx for idx, row in enumerate(rows) if re.match(r"^\s*\.program(?:\s|$)", row)]
    if len(start) < 2:
        return [text]
    assert all(not re.split(";|//", v)[0].strip() for v in rows[:start[0]])
    return ["\n" * i + "".join(rows[i:j]) for i, j in zip(start, start[1:] + [len(rows)])]


def main():
    if not __debug__:
        raise RuntimeError("assertions must be enabled")
    bundle = ROOT / "web/studio/wirelingo_core.js"
    previous = json.loads(corpus.RECORD.read_bytes())
    assert previous == corpus.current()
    inputs, oracle, files, multiprogram = [], [], {}, []
    for f in corpus.files():
        text = f.read_text()
        src = fragments(text)
        if len(src) > 1:
            multiprogram.append(f.name)
        good = words = blocks = 0
        for set_id, defines in enumerate(corpus.define_sets(text)):
            try:
                programs = asm.assemble_all(text, defines)
            except asm.AsmError:
                continue
            good += 1
            assert len(src) == len(programs)
            for i, (p, block) in enumerate(zip(programs, src)):
                words += len(p.words)
                blocks += 1
                assert asm.assemble(block, defines).words == p.words
                for base in (0, 256, 512):
                    inputs.append(dict(text=block, defines=defines, base=base))
                    oracle.append((
                        (f.name, set_id, i, base),
                        dict(
                            ok=True,
                            name=p.name,
                            words=hexes(p.words),
                            relocated=hexes(p.relocate(base)),
                            wrap=[p.wrap_bottom, p.wrap_top],
                            labels=p.labels,
                        ),
                    ))
        assert previous[f.name][1:] == [good, words] and good > 0
        files[f.name] = dict(good_sets=good, blocks=blocks, words=words)
    assert set(files) == set(previous)
    response = subprocess.run(
        ["node", "-e", RUNNER, str(bundle)],
        input=json.dumps(inputs),
        text=True,
        stdout=subprocess.PIPE,
        check=True,
    )
    observed = json.loads(response.stdout)
    assert len(observed) == len(oracle)
    failures = []
    for (key, want), actual in zip(oracle, observed):
        if any(v != actual.get(k) for k, v in want.items()):
            failures.append(dict(
                case=key,
                fields=[k for k, v in want.items() if v != actual.get(k)],
                errors=actual.get("errors", [])[:1],
            ))
    word_comparisons = sum(len(e[1]["words"]) for e in oracle)
    bundle_sha = hashlib.sha256(bundle.read_bytes()).hexdigest()
    print(
        f"Studio full-corpus parity: {len(files)} files, "
        f"{sum(v['good_sets'] for v in files.values())} define sets, "
        f"{len(oracle)} checks across bases [0, 256, 512], "
        f"{word_comparisons:,} relocated word comparisons, "
        f"{len(failures)} mismatches (bundle {bundle_sha[:12]})"
    )
    if failures:
        print(json.dumps(failures[:10], indent=2), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
