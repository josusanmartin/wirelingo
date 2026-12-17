"""Validate the 50 MHz input captures, then compress the records for the offline page."""

import base64
import hashlib
import json
from pathlib import Path
import sys
import zlib

LAB = Path(__file__).resolve().parent
sys.path.insert(0, str(LAB.parents[1] / "tools"))
from pe import rmii, ethchecked


def pack(folder):
    runs = {}
    for kind, prog in [
        ("rmii", rmii.firmware("rmii_match.pasm")),
        ("checked", ethchecked.program(1000)),
    ]:
        listing = {i: s.split(";")[0].strip() for i, s in prog.source_lines}
        for case in ("match", "low", "fcs", "type"):
            name = kind + "-" + case
            raw = (folder / (name + ".json")).read_bytes()
            rec = json.loads(raw)
            rows = rec["rows"]
            assert all(
                (r[8] in prog.words[-14:]) if r[9] else prog.words[r[3]] == r[8]
                for r in rows
            )
            rec["sha"] = hashlib.sha256(raw).hexdigest()
            rec["prog"] = [listing.get(i, "") for i in range(len(prog.words))]
            frame = bytes.fromhex(rec["raw"])
            assert len(frame) == 64 and rmii.fcs_ok(frame) == (case != "fcs")
            if kind == "rmii":
                assert (
                    rmii.from_dibits([s[0] for s in rows[44:332]])
                    == rmii.PREAMBLE + frame
                )
                assert rec["hit"] == ([149] if case in ("match", "fcs") else [])
            else:
                assert rec["raw"] == runs["rmii-" + case]["raw"]
                # Reconstruct the Manchester input from both halves of every bit.
                bits = []
                for i in range(50, 2930, 5):
                    a, b = rows[i + 1][0], rows[i + 3][0]
                    assert a != b
                    bits.append(b)
                assert (
                    bytes(
                        sum(bits[i + j] << j for j in range(8))
                        for i in range(0, len(bits), 8)
                    )
                    == rmii.PREAMBLE + frame
                )
                if case == "match":
                    assert rec["tx"] == [3426] and rec["busy"] == [2969]
                    assert rows[2931][7] == 0xC704DD7B
                    assert rmii.fcs_ok(bytes.fromhex(rec["reply"]))
                    rec["dt_ns"] = round(rec["dt_ns"], 3)
                else:
                    assert not any(r[1] or r[2] for r in rows)
            runs[name] = rec
    # R1 and ISR retain old data until the current field overwrites them.
    good, bad = (runs["rmii-" + case]["rows"] for case in ("match", "fcs"))
    assert [i for i, (x, y) in enumerate(zip(good, bad)) if x[:2] != y[:2]] == [328]
    assert good[142:328] == bad[142:328]
    assert good[328][0] ^ bad[328][0] == 1
    return base64.b64encode(
        zlib.compress(json.dumps(runs, separators=(",", ":")).encode(), 9)
    )


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Checks require Python assertions")
    target = LAB / "assets/ethernet.b64"
    payload = pack(Path(sys.argv[1]))
    if "--write" in sys.argv:
        target.write_bytes(payload)
    else:
        assert zlib.decompress(base64.b64decode(payload)) == zlib.decompress(
            base64.b64decode(target.read_bytes())
        )
    print("Eight Ethernet recordings checked")
