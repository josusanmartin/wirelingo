# 3-Core 8×4 `ttihp27a` Release Records

Evidence for the frozen shipping tree `c87d067d70f8029fa3a565ea3fbd9f7fd83716bb` (`src/` tree `854166a298085374f38f354806a11ab706dabdb4`; public history commit `55a7710fe7cb61201b8356ec50e93a1dc86073b2`, tree-identical to the local private qualification commit `158eb9d23de0e12c0b6359adfb4a4ce7ca32dfc2` whose pre-freeze parent of `test/model/test_sdf_prep.py` was cleaned of two local tool paths prior to publication), hardened on the official Tiny Tapeout `ttihp27a` flow (`LibreLane 3.1.0.dev4`, `IHP-Open-PDK 89d42ee6d2fd9b50b86a1aada6fee6673c3e6008`, `tt-support-tools 21568ef7dc774bfadfd3ff6793f36f8437d088b2`, preset `rt10-8x4-ttihp27a`, zero timing waivers).

## Reproducibility (3 Independent Clean Hardens: `cand1 == rel1 == rel2`)

`rel1` and `rel2` hardened the exact frozen shipping commit `S = 158eb9d23de0e12c0b6359adfb4a4ce7ca32dfc2` (tree `c87d067d70f8029fa3a565ea3fbd9f7fd83716bb`). `cand1` hardened an earlier clean tree whose `src/` differed only under non-synthesized `` `ifdef FORMAL `` guards. All three runs reproduced bit-exact identical physical outputs (with stated timestamp normalization for GDS `BGNLIB/BGNSTR` and OpenSTA SDF `DATE`):

- **Final netlist (`.nl.v` / `.v`) SHA-256:** `38deb232f35d7ca09745efc0ba0fa704923ee81f4925746bcc12c2ad0d9da71a`
- **Dates-zeroed GDS SHA-256:** `912e91f48677d4c2a6f995395f7d15be08f5c70ebd15271a2c68835a229ec109` ([gds-normalized.txt](gds-normalized.txt))
- **Shuttle `.oas` / `.lef` SHA-256:** [tt-submission.sha256](tt-submission.sha256) & [tt-submission-hashes.txt](tt-submission-hashes.txt)
- **Late-clock registers:** `64 registers 21 branches` ([late-clock.txt](late-clock.txt))
- **Date-zeroed OpenSTA SDFs (3-way identical):**
  - `slow` (`nom_slow_1p08V_125C`): `efb02abe2c609896e96c30603a03e9e37886b0136b1032c7540647b266bb5b1c`
  - `typ` (`nom_typ_1p20V_25C`): `55ad7f540522752b967ad717697dcad3aea32cbad6a90a4117f9fbac2073406e`
  - `fast` (`nom_fast_1p32V_m40C`): `180742ee455e73365ca71a5ad01642318697d40322250231dc8c296baf96dfe7`

## Signoff & Verification Records

- [sta-nonlatch-50mhz.txt](sta-nonlatch-50mhz.txt) — Receipted 50.0 MHz (`20.0 ns`) non-latch STA on `rel1`: `+0.0687 ns` slow (`_52701_/D`), `+3.4809 ns` typ, `+3.8998 ns` fast.
- [sta-nonlatch-48mhz.txt](sta-nonlatch-48mhz.txt) — Receipted 48.0 MHz (`20.832 ns`) non-latch STA on `rel1`: `+0.9007 ns` slow (`_52701_/D`), `+3.8969 ns` typ, `+4.3158 ns` fast.
- [hold-audit-0p25ns.txt](hold-audit-0p25ns.txt) — Tightened `0.25 ns` hold-uncertainty OpenSTA audit across all 3 corners: `+0.0757 ns` fast (`clk`), `+0.1085 ns` fast (`sck`), `0/0` violations.
- [precheck-rel1.md](precheck-rel1.md) — Official `ttihp27a` precheck on `rel1`: `10/10` checks PASS (incl. SG13CMOS5L DRC and `yowasp-yosys` Verilog syntax check).
- [equiv-rel1.txt](equiv-rel1.txt) — Formal netlist equivalence (`formal/equiv/equiv_check.sh --mutants`) on `rel1`: `VERDICT: EQUIVALENT`, `10,754/10,754` proven (`0` unproven), `59` cell types (`50` comb = Liberty), `9/9` planted netlist mutants caught.
- [extended-gl-83.txt](extended-gl-83.txt) — Extended functional gate-level suite on `38deb232…`: `83/83` cocotb tests PASS (incl. native `sigrok-cli` protocol decoders for `test_blind` and `test_post_freeze`).
- [pulse-teach-holdout/](pulse-teach-holdout/) — Judge-reproducible `pulse-teach` holdout seed `879826646236892377` receipts on both frozen 3-core RTL (`rtl/`, `0 ps` error) and authenticated `ttihp27a-rel1` slow-corner SDF (`slow-sdf/`, `8/8` valid replies with `280 ps` max reply-width error, `18/18` silent rejects; `revision.txt` preserves the original `189a34b7` capture pin whose outputs are byte-identical under the final pin, and `pulse-teach.xml` `file=` attributes were scrubbed to repo-relative paths).
- [../../docs/cold-bmc8/receipts/gl_slow_sdf.json](../../docs/cold-bmc8/receipts/gl_slow_sdf.json) — Fresh-context AI agent `BMC-8` transponder (`141` words, 2 cores, 0 host SPI) on `ttihp27a-rel1` slow-corner SDF: `12/12` positive (`19.9855–20.0027 µs` turnaround, `0.0172%` max TX pulse error, exact measured `50.0 µs` back-to-back IFG and `30.0 µs` post-glitch recovery) + `8/8` silent negatives.
- [release-check.log](release-check.log) — Full 9-receipt qualification verdict on `rel1`: **`RELEASE PASSED (SDF profile v2, slow target 50 MHz)`**.
  - All 9/9 `flow/release_evidence.py` jobs (`gl` 33/33, `sdf_auto_{slow,typ,fast}`, `precheck` 10/10, `nonlatch` 50 MHz, `checks`, `sdf_standard`, `sdf_v2`) exited `0`.
  - Transparency note: on the initial automated `release_check` invocation inside `release_evidence.py`, `clean_tree` flagged Python bytecode files inside the cloned validation checkout (printing its 5-item diagnostic display limit out of 32 `.pyc` files present in `validation/`, including 30 pytest-tagged `.pyc` files predating the verdict). We fixed `runner_env()` in `flow/release_evidence.py` to export `PYTHONDONTWRITEBYTECODE=1` (regression-tested in `test/model/test_release_runners.py`) and re-ran `flow/release_check.py` against all 9 unmodified receipts with a spotless `--shipping-root` at the exact same commit `158eb9d23de0e12c0b6359adfb4a4ce7ca32dfc2`.
  - Evidence archive (private, not in git): `wirelingo-release-evidence-158eb9d-ttihp27a-rel1.tar.gz` (`137,199,946` bytes, `1,108` payload files, `9` verified receipts + twin clean reproduction `ttihp27a-rel2`, SHA-256 `7bff1c781b21c28a380f207fcd4fba267c4a654c3d5c09c65a56026b422df6cb`). Note: this raw archive retains local home-directory prefixes in 79 payloads (plus `MANIFEST.json`/`README`) and tar owner metadata, so it stays private; any public export requires a separately sanitized derivative.
  - Redaction note: local user home-directory prefixes in `release-check.log` were replaced with `~/`.
