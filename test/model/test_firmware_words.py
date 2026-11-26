"""Every firmware/*.pasm (the parked debug probe excluded, never opened)
still assembles to the words recorded in firmware_words.json, under each of a
fixed list of define sets. The record was made with the assembler as it was
before the strict checks of test_asm_strict.py and before the firmware header
comments were rewritten, so it shows that neither changed one word, wrap,
label or pin directive of an existing program. The five eth10_48 programs
came later and were recorded with the strict assembler: for them the record
only pins the words from then on.

After a deliberate firmware change: PYTHONPATH=tools python3 test/model/test_firmware_words.py --write
"""
import hashlib
import json
import pathlib
import re
import sys

from pe import asm, postfreeze, postfreeze2

ROOT = pathlib.Path(__file__).resolve().parents[2]
RECORD = pathlib.Path(__file__).with_name("firmware_words.json")
FILLS = (3, 1, 2, 8, 16, 40)        # values tried for the constants a file takes from its caller
KNOWN = {"RX": 16, "TX": 8, "SDA": 0, "SCL": 1, "CLK": 2, "DAT": 3, "DQ": 0, "CEC": 2, "IR": 8, "MASK": 255,
         "TB": 128, "FOV": 0, "RS": 2, "GAP": 40, "LINEDIV": 32, "TURN": 63, "MTBS": 4, "TE": 3, "FERR": 1,
         "FLOST": 2, "F_GO": 0, "A": 0, "CPOL": 1, "ESC": 2}


def files():
    return [f for f in sorted((ROOT / "firmware").glob("*.pasm")) if not f.name.startswith("swd")]


def define_sets(text):
    """Three sets the tests use for programs whose constants depend on each
    other, then a set per fill value: each constant the file asks its caller
    for gets KNOWN's value (first fill) or the fill value."""
    sets = [postfreeze.dshot_bidir_defines(48e6), postfreeze2.modbus_defines(),
            {"D0": 0, "D1": 1, "PW": 50, "IV": 2000, "FG": 20000}]
    for n, fill in enumerate(FILLS):
        d = {}
        for _ in range(64):
            try:
                asm.assemble_all(text, d)
                break
            except asm.AsmError as e:
                m = re.search(r"unknown symbol '(\w+)'", str(e))
                if not m:
                    break
                d[m.group(1)] = KNOWN.get(m.group(1), fill) if n == 0 else fill
        if d not in sets:
            sets.append(d)
    return sets


def digest(text):
    """(sha256 over every define set's result, number of sets that assemble, words in them)."""
    h, good, words = hashlib.sha256(), 0, 0
    for d in define_sets(text):
        h.update(json.dumps(sorted(d.items())).encode())
        try:
            progs = asm.assemble_all(text, d)
        except asm.AsmError:
            h.update(b"error")
            continue
        good += 1
        for p in progs:
            words += len(p.words)
            h.update(json.dumps([p.name, p.origin, p.wrap_bottom, p.wrap_top, p.side_count, p.side_opt, p.side_pindir,
                                 sorted((k, repr(v)) for k, v in p.config.items()), sorted(p.labels.items()),
                                 p.words, sorted(p.reloc), sorted(p.data)]).encode())
    return h.hexdigest(), good, words


def current():
    return {f.name: list(digest(f.read_text())) for f in files()}


def test_firmware_assembles_to_the_recorded_words():
    record, now = json.loads(RECORD.read_text()), current()
    assert len(record) >= 70 and all(good >= 1 and words >= 1 for _, good, words in record.values())
    changed = [name for name in record if now.get(name) != record[name]]
    assert not changed, f"assembled words changed (or file gone): {changed}"
    assert sorted(now) == sorted(record), "a new firmware file: add it with --write"


if __name__ == "__main__":
    if sys.argv[1:] == ["--write"]:
        RECORD.write_text(json.dumps(current(), indent=1, sort_keys=True) + "\n")
    print(sum(now == json.loads(RECORD.read_text())[name] for name, now in current().items()), "of", len(files()), "match")
