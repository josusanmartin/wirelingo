"""Schema, leaderboard persistence, and Markdown table generation."""
import dataclasses
import datetime
import json
import pathlib
from typing import Any

CHALLENGE_DIR = pathlib.Path(__file__).resolve().parent
LEADERBOARD_JSON = CHALLENGE_DIR / "leaderboard.json"
LEADERBOARD_MD = CHALLENGE_DIR / "LEADERBOARD.md"

GATE_LABELS = {
    1: "G1: Model",
    2: "G2: 50 MHz Frozen RTL",
    3: "G3: 50 MHz Slow-Corner ttihp27a SDF",
}

VALID_DIRECTIONS = {"tx", "rx", "full_duplex", "cut_through"}
VALID_MODES = {
    "host_sustained",
    "autonomous_continuous",
    "host_pipelined_burst",
    "autonomous_burst",
    "hybrid",
}


@dataclasses.dataclass
class BenchResult:
    id: str
    tier: str
    title: str
    wire_mbps: float
    payload_mbps: float
    sustained_host_mbps: float
    clock_mhz: float
    bus_width_bits: int
    direction: str
    mode: str
    cores_used: int
    imem_words: int
    pins_used: str
    qspi_coexistence: str
    hostport_sck_mhz: float
    verified_bytes: int
    verified_frames: int
    duration_us: float
    integrity_check: str
    gate_num: int
    highest_gate: str
    sdf_corner: str
    netlist_sha256: str
    repro_cmd: str
    notes: str = ""
    extra: dict = dataclasses.field(default_factory=dict)
    timestamp_utc: str = ""
    clock_period_ns: float = 20.0
    sdf_sha256_without_date: str = ""
    pdk_revision: str = ""

    def validate(self) -> None:
        assert self.direction in VALID_DIRECTIONS, f"bad direction: {self.direction}"
        assert self.mode in VALID_MODES, f"bad mode: {self.mode}"
        assert 1 <= self.cores_used <= 3, f"frozen silicon has 3 cores, got {self.cores_used}"
        assert self.imem_words > 0, "imem_words must be > 0"
        assert self.wire_mbps > 0, "wire_mbps must be > 0"
        assert self.verified_bytes > 0 and self.verified_frames > 0, "must verify real framed data"
        assert self.gate_num in GATE_LABELS, f"bad gate_num: {self.gate_num}"
        assert self.integrity_check.strip(), "must declare an independent integrity check"

    def to_dict(self) -> dict[str, Any]:
        self.validate()
        d = dataclasses.asdict(self)
        if not d["timestamp_utc"]:
            d["timestamp_utc"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        return d


def load_leaderboard() -> dict:
    if LEADERBOARD_JSON.is_file():
        return json.loads(LEADERBOARD_JSON.read_text())
    return {"schema_version": 1, "entries": {}, "history": []}


def record_result(result: dict) -> dict:
    lb = load_leaderboard()
    entry_id = result["id"]
    lb["history"].append(result)
    prev = lb["entries"].get(entry_id)
    # Keep the highest verified gate (or latest run at the same gate) as the canonical row.
    if prev is None or result["gate_num"] >= prev["gate_num"]:
        lb["entries"][entry_id] = result
    LEADERBOARD_JSON.write_text(json.dumps(lb, indent=2) + "\n")
    render_markdown(lb)
    return lb


def record_typ_result(result: dict) -> dict:
    lb = load_leaderboard()
    typ_list = [x for x in lb.get("typ_characterization", []) if x.get("id") != result["id"]]
    typ_list.append(result)
    lb["typ_characterization"] = typ_list
    LEADERBOARD_JSON.write_text(json.dumps(lb, indent=2) + "\n")
    render_markdown(lb)
    return lb


def render_markdown(lb: dict | None = None) -> str:
    if lb is None:
        lb = load_leaderboard()
    entries = list(lb["entries"].values())
    entries.sort(key=lambda e: (-e["wire_mbps"], -e["gate_num"], -e["payload_mbps"], e["id"]))

    lines = [
        "# Wirelingo Frozen-Silicon Speed Challenge Leaderboard",
        "",
        "All entries run on the **100% hash-locked frozen 50.0 MHz `ttihp27a` 3-core ASIC** (all 18 tracked `src/` files, full release netlist `38deb232…`, date-normalized SDF corner, and all 5 IHP SG13CMOS5L PDK Verilog models SHA-256 verified before every Gate 3 run).",
        "Every entry moves **framed, independently verified digital protocol data** with real integrity checks (IEEE 802.3 CRC-32 FCS or 96-bit HW Fletcher-32×3 error detection + bit-flip negative test) and **zero X/Z** on active outputs in Gate 2/3. These are digital model/RTL/SDF results (silicon is unfabricated; external pad timing is unmeasured).",
        "",
        "> **Metric definitions & simulator limits (important):**",
        "> - **Active Wire Rate (Mbit/s):** Digital pin bit rate during the active burst or continuous stream (`bus_width × clock_mhz`). For burst modes (`tx600`, `tx750_15bit`, `fd1000_20pin`), this excludes host FIFO staging/refill/drain intervals (`fd1000_20pin` overlaps all 20 pins for `48` simultaneous clocks = `0.96 µs` per round; averaged over a full staging + burst + drain round of ~926 clocks, sustained round average is ≈58 Mbit/s).",
        "> - **Framed Rate (Mbit/s):** Total verified framed bytes (header + application payload + FCS) over the active wire window. Application-payload-only goodput over the same active window is `593.75 Mbit/s` for `tx750_15bit` and `743.75 Mbit/s` aggregate for `fd1000_20pin` (also recorded in `leaderboard.json`).",
        "> - **Host QSPI (Mbit/s):** Measured delivered verified bytes over elapsed host QSPI transaction clocks (not synthetic constants and not just the 200 Mbit/s quad data-phase peak).",
        "> - **Icarus SDF limit:** `flow/sdf_prep.py` preserves all sequential, latch, clock-gate, and SRAM interconnect delays, but Icarus Verilog drops `3,964` `TIMINGCHECK` setup/hold blocks; static setup/hold closure is established separately by OpenSTA (`+0.0687 ns` slow setup, `+0.0757 ns` fast hold at `0.25 ns` uncertainty).",
        "",
        "## Official 50.0 MHz Slow-Corner Digital Leaderboard",
        "",
        "| Rank | Tier | Entry | Active Wire (Mbit/s) | Framed Rate (Mbit/s) | Host QSPI (Mbit/s) | Mode | Dir | Width | Cores | IMEM | Verified | Integrity Check | Highest Gate |",
        "|---:|:---:|---|---:|---:|---:|---|---|---:|---:|---:|---|---|---|",
    ]
    for rank, e in enumerate(entries, 1):
        verified = f"{e['verified_frames']}f / {e['verified_bytes']}B ({e['duration_us']:.1f} us)"
        host_str = f"{e['sustained_host_mbps']:.1f}" if e["sustained_host_mbps"] > 0 else "0 (auton/buf)"
        lines.append(
            f"| {rank} | {e['tier']} | `{e['id']}` — {e['title']} | **{e['wire_mbps']:.1f}** | "
            f"{e['payload_mbps']:.1f} | {host_str} | `{e['mode']}` | `{e['direction']}` | "
            f"{e['bus_width_bits']}b | {e['cores_used']} | {e['imem_words']}w | {verified} | "
            f"{e['integrity_check']} | **{e['highest_gate']}** |"
        )

    lines += [
        "",
        "## Pinout, Coexistence & Reproducibility Details",
        "",
        "| Entry | Pins Used | QSPI Coexistence | SCK (MHz) | Period (ns) | SDF Corner | Netlist SHA-256 (16) | SDF Norm SHA-256 (16) | Notes |",
        "|---|---|---|---:|---:|---|---|---|---|",
    ]
    for e in entries:
        nl = e["netlist_sha256"][:16] if e["netlist_sha256"] else "—"
        sdf_h = e.get("sdf_sha256_without_date", "")[:16] or "—"
        per = e.get("clock_period_ns", 20.0)
        lines.append(
            f"| `{e['id']}` | `{e['pins_used']}` | `{e['qspi_coexistence']}` | "
            f"{e['hostport_sck_mhz']:.1f} | {per:g} | `{e['sdf_corner']}` | `{nl}` | `{sdf_h}` | {e['notes']} |"
        )

    typ_chars = lb.get("typ_characterization", [])
    if typ_chars:
        lines += [
            "",
            "## Secondary Appendix: Typical-Silicon Room-Temp Characterization (`nom_typ_1p20V_25C`)",
            "",
            "> **Note:** Separate from the official `50.0 MHz` slow-corner Tapeout signoff table above.",
            "> Post-PnR OpenSTA on `ttihp27a-rel1` (`38deb232f35d7ca0…`) closes `nom_typ_1p20V_25C` (1.20 V, 25°C) at `20.0 ns` with `+3.4809 ns` non-latch slack on `uo_out[7]` / `sck` (`evidence/8x4-release-ttihp27a/sta-nonlatch-50mhz.txt`) and `+6.31 ns` on `clk` (`evidence/8x4-release-ttihp27a/hold-audit-0p25ns.txt`; derived `20.0 − 6.31 = 13.69 ns` / `73.0 MHz`, not a separate 14 ns STA run).",
            "> Verified below in digital `14.0 ns` (`71.43 MHz`) typical-corner burst simulations with staging host SCK kept at `50.0 MHz` (`20.0 ns`).",
            "",
            "| Entry | Period (ns) | Clock (MHz) | Active Burst (Mbit/s) | Framed Rate (Mbit/s) | Dir | Width | Verified | SDF Corner | Netlist SHA-256 (16) | Repro Command |",
            "|---|---:|---:|---:|---:|---|---:|---|---|---|---|",
        ]
        for c in sorted(typ_chars, key=lambda x: -x["wire_mbps"]):
            per = c.get("clock_period_ns", 14.0)
            lines.append(
                f"| `{c['id']}` — {c['title']} | {per:g} | {c['clock_mhz']:.2f} | **{c['wire_mbps']:.1f}** | "
                f"{c['payload_mbps']:.1f} | `{c['direction']}` | {c['bus_width_bits']}b | "
                f"{c['verified_frames']}f / {c['verified_bytes']}B | `{c['sdf_corner']}` | `{c['netlist_sha256'][:16]}` | `{c['repro_cmd']}` |"
            )

    lines += [
        "",
        "## Reproduce",
        "",
        "```bash",
        "# Gate 1 (Python cycle model, <1 s per entry):",
        "python3 bench/speed_challenge/bench_speed.py --challenger all --gate 1",
        "",
        "# Gate 2 (50 MHz Frozen RTL, Icarus + cocotb):",
        "python3 bench/speed_challenge/bench_speed.py --challenger all --gate 2",
        "",
        "# Gate 3 (50 MHz Post-Layout Slow-Corner ttihp27a SDF via flow/sdf_prep.py):",
        "python3 bench/speed_challenge/bench_speed.py --challenger all --gate 3 --run-dir <ttihp27a-run-dir>",
        "```",
        "",
    ]
    md = "\n".join(lines)
    LEADERBOARD_MD.write_text(md)
    return md
