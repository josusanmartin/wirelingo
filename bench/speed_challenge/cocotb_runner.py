"""Unified cocotb entrypoint for Gate 2 (Frozen RTL) and Gate 3 (Slow-Corner SDF).

Supports running one or multiple comma-separated challengers inside a single
simulator invocation so Gate 3 pays the ~$sdf_annotate startup cost once per batch.
Each challenger resets the DUT cleanly via setup_dut(dut) and verifies chip ID.
"""
import json
import os
import pathlib
import sys
import time

CHALLENGE_DIR = pathlib.Path(__file__).resolve().parent
if str(CHALLENGE_DIR) not in sys.path:
    sys.path.insert(0, str(CHALLENGE_DIR))

import cocotb  # noqa: E402
from protocols import REGISTRY  # noqa: E402


@cocotb.test()
async def test_speed_challenger(dut):
    raw_ids = os.environ["SPEED_CHALLENGER"]
    cids = [s.strip() for s in raw_ids.split(",") if s.strip()]
    result_path = pathlib.Path(os.environ["SPEED_RESULT_JSON"])
    out = {}
    for cid in cids:
        if cid not in REGISTRY:
            raise KeyError(f"Unknown challenger '{cid}'. Available: {sorted(REGISTRY)}")
        t0 = time.monotonic()
        res = await REGISTRY[cid]["run_rtl"](dut)
        res["_sim_seconds"] = round(time.monotonic() - t0, 2)
        out[cid] = res
        cocotb.log.info(
            f"[SPEED_DONE] {cid} wire={res['wire_mbps']:.1f} Mbit/s "
            f"payload={res['payload_mbps']:.1f} Mbit/s ({res['_sim_seconds']}s)"
        )
    result_path.parent.mkdir(parents=True, exist_ok=True)
    result_path.write_text(json.dumps(out, indent=2) + "\n")
