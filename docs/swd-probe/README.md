# SWD ARM Cortex-M Debug Probe — Full 50 MHz Post-Layout Slow-Corner SDF Simulation

A complete, self-contained **ARM ADIv5.2 Serial Wire Debug (SWD)** Debug Access Port
(DAP) probe demonstration driving the unmodified **22-word**
[firmware/swd_probe.pasm](../../firmware/swd_probe.pasm) bit engine on the frozen
**3-core 8×4 `ttihp27a` Wirelingo design** (`ID = 0x50453303`, `src/` unmodified),
verified across all 4 simulation layers including authenticated **`ttihp27a-rel1`
50 MHz post-layout slow-corner SDF simulation** (`nom_slow_1p08V_125C`, netlist
`38deb232…`, date-zeroed SDF `efb02abe…`, and all 5 official `89d42ee6` PDK models).

## Wire Configuration, Ownership Monitoring & Scope (`CLKDIV = 3 << 8` at 50.0 MHz)

| Signal | Logical Pin | Pad | Direction & Timing |
|---|---|---|---|
| `SWCLK` | `P2` | `uio[2]` | Side-set output (`A_POE = 1 << 2`), idle LOW; 12 clocks/cycle = **4.1667 MHz** (`240.0 ns` period, `120 ns` HIGH / `120 ns` LOW nominal) |
| `SWDIO` | `P3` | `uio[3]` | Bidirectional open/tristate (`OUT`/`SET`/`IN`, external pull-up HIGH); probe changes on falling `SWCLK` and clocks Arm ADIv5.2 Table B4-6 released turnarounds (`SWDIO` Hi-Z): `1` released clock after every header, every write ACK, every successful read parity bit, and every valid `WAIT`/`FAULT` ACK, and **`34` released clocks** (`32` possible data + `1` parity + `1` return turnaround) on any invalid/no-ACK response (`0` bus-contention events and `0 ps` overlap duration across `1,441` `SWCLK` rising edges) |

- **Engine vs. host boundary:** `swd_probe.pasm` (22 words, unchanged) provides two minimal bit-level primitives (`write_bits(n, val)` and `read_bits(n)`). The host driver composes SWD packets, enforces Arm IHI 0031G (ADIv5.2) Table B4-6 bus ownership (`read_bits(34)` for `32 data + 1 parity + 1 return trn` on `OK` reads AND on invalid/no-ACK responses so a target still driving a data phase cannot collide with the host and the next header cannot be consumed as write data; `read_bits(1)` after legitimate `WAIT`/`FAULT` ACKs and before write data), and drives `WAIT` retry, `FAULT`/`ABORT` recovery, and parity-checking policy.
- **Verification oracle & peer scope:** The responder (`SwdDapTarget`) is a cycle-accurate synthetic ADIv5.2 SW-DP + AHB-AP register fixture (not a physical Cortex-M chip). Every wire transaction across all 1,441 `SWCLK` rising edges is checked by an independent wire-level turnaround/contention monitor (`SwdWireMonitor`: verifying `>= 1` released clock on valid `WAIT`/`FAULT` and `>= 34` released clocks on invalid/no-ACK) and also verified with third-party `libsigrokdecode`'s `swd` decoder (identical 79-annotation decode across cycle model and frozen RTL: 24 transfers + 2 line resets + JTAG→SWD + 1 injected parity error across Steps 1–11, plus Step 12's corrupted-ACK `ERROR` followed by the clean `IDCODE / OK / 0x2ba01477` recovery read).
- **Monitored ownership interval:**
  - In RTL, functional GL, and post-layout SDF simulation (`test_swd_rtl.py`), the monitor inspects both chip OE (`dut.uio_oe[3]`) and effective delayed pad-side target OE (`dut.ext_oe_d[3]`) at **every signal transition** of `uio_out`, `uio_oe`, `ext_oe_d`, and `ext_val_d` (`ownership_monitor_scope = "all_transitions_uio_out_uio_oe_ext_oe_d_ext_val_d"`).
  - In the Python cycle model (`run_model.py`), the monitor hooks `mh.step` to sample **every chip clock cycle including host-SPI bus cycles** (`ownership_monitor_scope = "every_chip_clock_cycle_including_host_spi"`), plus every target OE transition.

## 12-Step ARM ADIv5.2 DAP Test Sequence ([swd_protocol.py](swd_protocol.py))

Verified identically against `SwdDapTarget` (with `TB_EXT_DELAY = 4 ns` target pad delay in slow-corner SDF simulation):

| # | Check | Wire Operation & Expected Outcome |
|---:|---|---|
| 1 | `jtag_locked_no_ack` | Attempt `DPIDR` read before JTAG-to-SWD switch → target remains locked in `JTAG_LOCKED`, probe reads `ACK = 0b111` (floating pull-up, invalid/no-ACK) and clocks 34 released cycles per Arm Table B4-6 before idle |
| 2 | `line_reset_jtag_to_swd` | Drive 56×`1` + 16-bit JTAG-to-SWD `0xE79E` (LSB-first) + 56×`1` + 8×`0` idle → target transitions `JTAG_LOCKED → RESET1 → SWITCHED → RESET2 → SWD_ACTIVE` |
| 3 | `read_dpidr` | Read `DP 0x0` (`DPIDR`) → `ACK = 0b001 (OK)`, `0x2BA01477` (Cortex-M3/M4 SW-DP v1), wire parity OK (`popcount(data) & 1 == par`), 1-bit released return turnaround |
| 4 | `write_abort_clear` | Write `DP 0x0` (`ABORT = 0x0000001E`) → `ACK = 0b001 (OK)` |
| 5 | `write_read_ctrl_stat` | Write `DP 0x4` (`CTRL/STAT = 0x50000000`, `CSYSPWRUPREQ \| CDBGPWRUPREQ`) and read back → `ACK = 0b001 (OK)`, `0xF0000000` (power-up ACKs set), parity OK |
| 6 | `write_select_ap_bank_f` | Write `DP 0x8` (`SELECT = 0x000000F0`, `APSEL=0, APBANKSEL=0xF`) → `ACK = 0b001 (OK)` |
| 7 | `ap_read_idr_pipelined` | Pipelined `AP read(0xC)` followed by `DP read(0xC)` (`RDBUFF`) → `ACK = 0b001 (OK)`, `0x24770011` (Cortex-M4 AHB-AP IDR), parity OK |
| 8 | `ap_read_tar_bank0` | Write `SELECT = 0x00000000`, pipelined `AP read(0x4)` + `DP RDBUFF` → `ACK = 0b001 (OK)`, `0xE000ED00` (CPUID TAR), parity OK |
| 9 | `error_ack_wait_retry` | **Arm ADIv5.2 B4.2.3:** With 2 `WAIT`s armed, verify `DP CTRL/STAT` remains exempt (`ACK = OK`, `0xF0000000`, `WAIT` count unchanged); then read eligible `AP CSW` (`AP 0x0`) → probe observes 2× `ACK = 0b010 (WAIT)` (each with 1-bit released return turnaround), retries in host driver, succeeds on attempt 3, and reads `0x23000012` via `DP RDBUFF` |
| 10 | `error_ack_fault_and_abort_recovery` | **Arm ADIv5.2 B4.2.4:** With `sticky_fault` active, eligible `AP TAR` read returns `ACK = 0b100 (FAULT)` (with 1-bit released return turnaround); verify `DP CTRL/STAT` remains accessible with `ACK = OK` and `STICKYERR` bit 5 set (`0xF0000020`); clear via `DP ABORT (0x0000001E)`, verify `CTRL/STAT` clears to `0xF0000000`, and recover `AP TAR` (`0xE000ED00`) via `DP RDBUFF` |
| 11 | `error_parity_detect_and_recover` | Target corrupts read parity bit once on `DPIDR` → host driver strictly flags `parity_ok = False` (while still clocking return turnaround), then recovers cleanly on the next `DPIDR` read (`0x2BA01477`, `parity_ok = True`) |
| 12 | `error_corrupt_ack_no_contention` | **Arm ADIv5.2 Table B4-6 contention control:** Corrupt one outbound target ACK bit on a valid `DPIDR` read (`0b001 → 0b011`) while the target still drives its queued 32-bit `RDATA` + parity → host detects invalid ACK `0b011`, keeps `SWDIO` released for 34 clocks with **`0` simultaneous OE overlap** (`0 ps`), and the immediately following `DPIDR` read cleanly returns `0x2BA01477` with valid parity |

## 4-Layer Simulation Verification Results (50.0 MHz / `20.0 ns`)

| Layer | DAP Checks | `SWCLK` Rising Edges | `SWCLK` Freq | Min `SWCLK` High / Low | Min `SWDIO` Write Setup / Hold | Min Return / Write / Inv-ACK | Bus Contention | Receipt |
|---|---:|---:|---|---|---|---|---|---|
| Python cycle model (`pe.modelhost`, [run_model.py](run_model.py)) | **12 / 12** | `1,441` | `4.1667 MHz` | `120.00 / 120.00 ns` | `120.00 / 120.00 ns` | `1 / 1 / 34` clk (`0` viol.) | `0` (`0 ps`) | [model_50mhz.json](../../evidence/8x4-release-ttihp27a/swd-probe/model_50mhz.json) |
| Frozen 50 MHz 3-core RTL simulation (`src/`) | **12 / 12** | `1,441` | `4.1667 MHz` | `120.00 / 120.00 ns` | `120.00 / 120.00 ns` | `1 / 1 / 34` clk (`0` viol.) | `0` (`0 ps`) | [rtl_50mhz.json](../../evidence/8x4-release-ttihp27a/swd-probe/rtl_50mhz.json) |
| `ttihp27a-rel1` Functional GL simulation (`38deb232…`, official PDK `89d42ee6`) | **12 / 12** | `1,441` | `4.1667 MHz` | `120.00 / 120.00 ns` | `120.00 / 120.00 ns` | `1 / 1 / 34` clk (`0` viol.) | `0` (`0 ps`) | [gl_func_50mhz.json](../../evidence/8x4-release-ttihp27a/swd-probe/gl_func_50mhz.json) |
| **`ttihp27a-rel1` Post-Layout Slow-Corner SDF simulation (`nom_slow_1p08V_125C`, official PDK `89d42ee6`)** | **12 / 12** | **`1,441`** | **`4.1667 MHz`** (`240.00 ns` min/max) | **`119.86 / 120.14 ns`** | **`119.88 / 119.57 ns`** | **`1 / 1 / 34` clk (`0` viol.)** | **`0` (`0 ps`)** | [gl_slow_sdf_50mhz.json](../../evidence/8x4-release-ttihp27a/swd-probe/gl_slow_sdf_50mhz.json) |

*(Post-layout slow-corner SDF simulation ran with `TB_EXT_DELAY=4 ns`, `$sdf_annotate` verified with **0 unexpected SDF/VPI errors** (2 documented OpenSTA header-field lines in `annotate.sdf:9,11`, plus Icarus Verilog's standing `multi-bit module path delays ... using the LSB delay` notice), `sdf_delayed = true` asserted (`clk_to_pin_ps = [4809, 4949]`), and all 5 official `89d42ee6` PDK model SHA-256 digests + netlist `38deb232…` + date-zeroed SDF `efb02abe…` bound inside the JSON receipt.)*

## Replay Commands

```sh
# 0. Fetch & authenticate the 5 official release PDK models (89d42ee6):
python3 docs/judge/fetch_pdk_models.py --out /tmp/wirelingo-pdk-official

# 1. Cycle model (< 1 s, no simulator required):
python3 docs/swd-probe/run_model.py \
  --out evidence/8x4-release-ttihp27a/swd-probe/model_50mhz.json

# 2. Frozen 50 MHz 3-core RTL simulation (cocotb + Icarus Verilog):
PYTHONPATH=$PWD/docs/swd-probe:$PWD/test:$PWD/tools \
  SWD_RECEIPT_OUT=$PWD/evidence/8x4-release-ttihp27a/swd-probe/rtl_50mhz.json \
  make -C test SIM=icarus TB=top IMEM=sram PE_CLK_NS=20 PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 \
  COCOTB_TEST_MODULES=test_swd_rtl

# 3. Authenticated ttihp27a-rel1 50 MHz slow-corner SDF simulation (OSS CAD Suite + official 89d42ee6 PDK):
mkdir -p /tmp/swd_sdf
python3 flow/sdf_prep.py "$RELEASE_NL" "$SLOW_SDF" /tmp/swd_sdf/netlist.v /tmp/swd_sdf/annotate.sdf
PYTHONPATH=$PWD/docs/swd-probe:$PWD/test:$PWD/tools \
  PDK_ROOT=/tmp/wirelingo-pdk-official GATES=yes SWD_EXPECT_SDF=1 \
  SWD_SDF_CORNER=nom_slow_1p08V_125C SWD_RAW_NL="$RELEASE_NL" SWD_RAW_SDF="$SLOW_SDF" \
  SWD_RECEIPT_OUT=$PWD/evidence/8x4-release-ttihp27a/swd-probe/gl_slow_sdf_50mhz.json \
  make -C test GATES=yes SIM=icarus TB=top IMEM=sram SDF_MTM=typ TB_EXT_DELAY=4 PE_CLK_NS=20 \
  PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 SDF=/tmp/swd_sdf/annotate.sdf \
  GATE_LEVEL_NETLIST=/tmp/swd_sdf/netlist.v COCOTB_TEST_MODULES=test_swd_rtl
```
