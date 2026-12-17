"""Check the USB captures against the archived rows, host log and line cells."""

from pathlib import Path
import sys
import hashlib
from build import read_data
from pe import usb
import json


def verify(folder):
    embedded = read_data("usb-layout.b64")
    for key, record in embedded["runs"].items():
        raw = (folder / (key + ".json")).read_bytes()
        capture = json.loads(raw)
        assert embedded["sha"][key] == hashlib.sha256(raw).hexdigest(), key
        for prop in ("rows", "marks", "bit"):
            assert record[prop] == capture[prop]
        packets = record["packs"]
        assert [p["hex"] for p in packets] == capture["wire"][-len(packets) :]
        rows, bit = record["rows"], record["bit"]
        assert all(r[3] & 128 and not (r[1] & r[2] & 3) for r in rows)
        assert sum(p["b"] - p["a"] for p in packets) == sum(
            1 for r in rows if (r[1] | r[2]) & 3
        )
        for p in packets:
            a, b = p["a"], p["b"]
            oe = 1 if p["side"] == "device" else 2
            assert all(r[oe] & 3 == 3 for r in rows[a:b])
            levels = ["0KJ?"[r[0] & 3] for r in rows[a + bit // 2 : b : bit]]
            frame = bytes.fromhex(p["hex"])
            assert usb.encode(frame) == levels
            if p["tag"].startswith("DATA"):
                assert usb.crc16(frame[1:-2]) == frame[-2:]
            if p["tag"] in ("IN", "OUT", "SETUP"):
                val = int.from_bytes(frame[1:], "little")
                assert (
                    (usb.crc5(val & 2047) != (val >> 11))
                    == p["bad"]
                    == (key.endswith("-crc") and p == packets[0])
                )
        print(key, len(rows), "samples checked")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Python assertions required")
    verify(Path(sys.argv[1]))
