# Cold Engineering Notes — BMC-8 Autonomous Transponder

## 1. Architecture Overview

The BMC-8 (`250 kbit/s` Bi-Phase Mark) transponder is implemented entirely in firmware on the frozen 3-core Wirelingo v0.3 ASIC (`PKG3`, ID `0x50453303`, `48.0 MHz` system clock) using **2 cores** with **zero host SPI activity** after initial firmware load and enable:

- **Core 0 (`docs/cold-bmc8/bmc8_rx.pasm`, 93 / 256 words):** Autonomous receiver, pulse-width classifier, CRC-8/SMBUS verifier, EOF/quiet-turnaround checker, and turnaround scheduler.
  - Reads `REQ` on `ui[0]` (`P16` / `ui0`) through the standard 2-flop pad synchronizer (`SYNC_BYPASS = 0`).
  - Runs at `CLKDIV = 1` (`48.0 MHz`, `1 tick = 1 clock = 20.833 ns`) for single-clock edge resolution.
  - Drives virtual pins `V0..V7` (`P24..P31`, `OUT_BASE = 24, OUT_COUNT = 8`) with the reply payload byte `DATA ^ 0xA5` and pulses global flag `F0` at the exact turnaround instant.
  - Immediately re-arms after triggering Core 1, allowing full-duplex/overlapped reception of a new request even while Core 1 is still transmitting the prior reply.
- **Core 1 (`docs/cold-bmc8/bmc8_tx.pasm`, 48 / 256 words):** Autonomous cycle-exact BMC-8 transmitter.
  - Owns `REP` on `uo[0]` (`P8` / `uo0`, idle LOW `0`, push-pull) via `PIN_OWNER_LO = 0x00010000`.
  - Runs at `CLKDIV = 1` (`48.0 MHz`), sleeping on `wait 1 flag 0 clear` with `REP` strictly LOW until Core 0 asserts `F0`.
  - Immediately drives the first preamble rising edge on wakeup, reads `DATA ^ 0xA5` from `V0..V7` (`IN_BASE = 24`) during the first `2.0 us` preamble half-bit, transmits the full frame (`8` preamble `1`-bits, `6.0 us H / 6.0 us L` sync mark, `[0x5A, DATA ^ 0xA5, CRC8]`, and EOF closing edge / optional `2.0 us` HIGH tail), and returns to `wait 1 flag 0 clear`.
- **Core 2:** Unused (disabled).

### Resource Summary

| Core | Program | Path | Words | Bank Limit | Utilization |
|---|---|---|---:|---:|---:|
| Core 0 | `bmc8_rx` | `docs/cold-bmc8/bmc8_rx.pasm` | 93 | 256 | 36.3% |
| Core 1 | `bmc8_tx` | `docs/cold-bmc8/bmc8_tx.pasm` | 48 | 256 | 18.8% |
| Core 2 | *(unused)* | — | 0 | 256 | 0.0% |
| **Total** | | | **141** | **768** | **18.4%** |

Loader: `docs/cold-bmc8/load_bmc8.py` emits **11 standard 1-bit SPI write frames** (`709` bytes total) via `build_frames()`:
1. Disable cores `0..2` and clear FIFOs (`CTRL = 0x00070000`).
2. Reset global flags (`FLAGS_CLR = 0xFF`), `SYNC_BYPASS = 0`, `PIN_OWNER` (`P8 -> core 1`, `V0..V7 -> core 0`), `OD_MASK = 0`, `PIN_OUT = 0`, `PIN_OE = 0`, `LINECFG = 0`.
3. Load Core 0 IMEM, core config registers, and `CRCCTRL = 0x00170007` (`POLY_HI = 0, CRC = 0`).
4. Load Core 1 IMEM, core config registers, and `CRCCTRL = 0x00270007` (`POLY_HI = 0, CRC = 0`).
5. Final frame: `CTRL = 0x00000303` (restart and enable Cores 0 and 1 simultaneously).

---

## 2. Hardware CRC-8/SMBUS Implementation

The protocol specifies `CRC-8/SMBUS` (`poly = 0x07`, `init = 0x00`, MSB-first, `xorout = 0x00`). This maps directly to the frozen chip's hardware CRC tap (`docs/isa.md` §4.5) with zero software polynomial-division instructions:

- **Core 0 (RX):** `CRCCTRL = 0x00170007` (`POLY = 0x0007`, `CRC_W = 7` -> `W = 8`, `IN_TAP = 1`, `OUT_TAP = 0`).
  - Before Bit 0: `mov crc, null` sets `CRC = 0x00`.
  - As each of the 24 BMC bits (`ADDR`, `DATA`, `CRC8`) is decoded MSB-first, `in null, 1` (for `0`) or `in r3, 1` (for `1`) shifts the bit into `ISR` and simultaneously feeds it into the CRC LFSR.
  - After Bit 23, `CRC == 0x00` if and only if the received 24-bit codeword has a valid CRC-8/SMBUS checksum.
- **Core 1 (TX):** `CRCCTRL = 0x00270007` (`POLY = 0x0007`, `CRC_W = 7` -> `W = 8`, `IN_TAP = 0`, `OUT_TAP = 1`).
  - Before Bit 0: `mov crc, null` sets `CRC = 0x00`, and `OSR` holds `{0x5A, DATA ^ 0xA5, 16'b0}` with `.shift_out left`.
  - During the 16 payload bits, each `out r0, 1` extracts the next MSB to transmit and feeds it into the CRC LFSR automatically.
  - Between Bit 15 and Bit 16 (inside a pre-budgeted 10-clock alignment window at the end of Bit 15 so Bit 16 still begins at exact clock `192`), Core 1 copies `CRC` into `OSR[31:24]` (`mov r1, crc`, `mov isr, null`, `in r1, 8`, `in null, 24`, `mov osr, isr`) and transmits the 8 CRC bits with zero timing discontinuity.

**Algebraic observation:** Because the CRC-8/SMBUS generator polynomial `x^8 + x^2 + x + 1` (`0x107`) is divisible by `(x + 1)`, every valid 24-bit codeword `[ADDR, DATA, CRC8]` has even Hamming weight (even number of `1`s and even number of `0`s). Since Bit 0 starts with a rising edge from LOW, `last_level` at the end of Bit 23 is always `0` and `!last_level` is always `1` (producing the `2.0 us` EOF HIGH tail) for all 256 valid requests and all 256 valid replies. Both `bmc8_rx.pasm` and `bmc8_tx.pasm` nonetheless implement both `!last_level == 0` and `!last_level == 1` branches completely (Core 1 inspects `jmp !pin uo0, tx_idle` immediately after `pin uo0, toggle` using `uo[0]` output-register readback).

---

## 3. Timing Analysis & Margins

At `48.0 MHz` (`1.000 us = 48` clocks; `20.833 ns/clk`, or `20.834 ns/clk` in cocotb):

### Receiver (`bmc8_rx.pasm`) Pulse Classification

Every edge timestamp is captured one clock after `wait 0/1 pin ui0` completes using the v0.3 `TICKS` counter (`mov r2, ticks`), and width is computed as `(t_now - t_prev) mod 2^16`. Using polarity-tracked level waits (`F1` toggled via `flag tog 1`) rather than edge waits guarantees that even a sub-microsecond glitch that returns before the next `wait` executes is caught immediately and rejected as `< MIN_HALF`.

| Pulse Class | Nominal | Spec `±6%` Range | RX Accept Window | Effective Tolerance | Margin Beyond `±6%` |
|---|---|---|---|---|---|
| Half-bit (`0.5 T`) | `96` clk (`2.00 us`) | `[90.2, 101.8]` clk | `[86, 106]` clk (`1.79–2.21 us`) | `±10.4%` | `4.2` clk (`88 ns`) each side |
| Full-bit (`1.0 T`) | `192` clk (`4.00 us`) | `[180.5, 203.5]` clk | `[172, 212]` clk (`3.58–4.42 us`) | `±10.4%` | `8.5` clk (`177 ns`) each side |
| Sync half (`1.5 T`) | `288` clk (`6.00 us`) | `[270.7, 305.3]` clk | `[258, 318]` clk (`5.38–6.63 us`) | `±10.4%` | `12.7` clk (`265 ns`) each side |

Clean forbidden deadbands reject all malformed pulses:
- `< 86` clk: glitches / too fast (rejected)
- `107..171` clk: forbidden zone between `0.5 T` and `1.0 T` (e.g. `0.75 T = 144` clk rejected)
- `213..257` clk: forbidden zone between `1.0 T` and `1.5 T` (e.g. `1.25 T = 240` clk rejected)
- `> 318` clk: too slow / truncated / stuck line (timeout aborts within `<= 6.9 us`)
- Both halves of every `1` bit are independently validated in `[86, 106]` clk (rejects unpaired half-bits and asymmetric `1` bits).
- All 16 preamble half-bits (`H, L` × 8) and both `1.5 T` sync halves (`H`, then `L`) are validated.
- After Bit 23 (`t_end`), the optional `0.5 T` EOF HIGH tail is validated in `[86, 106]` clk, and `REQ` must remain strictly LOW for the entire remaining turnaround (`wait 1 pin REQ timeout r3`), catching extra trailing bits (`25+` bits) and turnaround glitches.
- On any rejection (`rx_reset`), Core 0 waits for `REQ == 0` and then requires `337` clocks (`7.02 us`, strictly longer than `MAX_SYNC = 6.63 us`) of continuous LOW before re-arming, preventing mid-burst false-locking while still recovering well inside the `40.0 us` idle window. At boot (`rx_boot`), Core 0 arms immediately once `REQ == 0`.

### Transmitter (`bmc8_tx.pasm`) & Turnaround Precision

- **TX pulse widths:** Cycle-counted at `CLKDIV = 1`:
  - Every half-bit (`0.5 T`) = exact **`96` clocks** (`2.000 us`, `0.000%` error vs `±5%` spec; `0.003%` at `20.834 ns` cocotb clock).
  - Every full-bit (`1.0 T`) = exact **`192` clocks** (`4.000 us`, `0.000%` error).
  - Every sync half (`1.5 T`) = exact **`288` clocks** (`6.000 us`, `0.000%` error).
  - EOF HIGH tail = exact **`96` clocks** (`2.000 us`, `0.000%` error).
- **Turnaround timing:** `t_end` is captured in `r0` at Bit 23's closing edge; Core 0 computes `r3 = TARGET_TRIG - (ticks - r0)` with `TARGET_TRIG = 947`, compensating automatically for both EOF subcases and sender bit-rate variations (`±6%`).
  - Python cycle model (`48.000 MHz`): **`20.000 us`** (`960` clocks exact across all 256 payloads and `-8%..+8%` rate sweep).
  - Frozen 3-core RTL cocotb (`20.834 ns` clock, asynchronous sub-cycle phases): **`19.980 – 19.996 us`** (nearly `±2.0 us` margin inside `[18.0, 22.0] us`).

---

## 4. Self-Verification Results

### A. Python Cycle-Accurate Model (`docs/cold-bmc8/verify_bmc8.py`)

Run with `PYTHONPATH=tools python3 docs/cold-bmc8/verify_bmc8.py`:
- **CRC-8/SMBUS reference check values:** `CRC8(0xA5, 0x00) = 0x59`, `CRC8(0xA5, 0xFF) = 0xAA`, `CRC8(0x5A, 0xA5) = 0xFC` — PASS.
- **Immediate-boot request** (`2.0 us` after `CTRL` enable): reply `[0x5A, 0xA5, 0xFC]`, turnaround `20.000 us` (`960` clk), `0.000%` TX pulse error — PASS.
- **Exhaustive 256/256 payloads (`DATA = 0x00..0xFF`)** in one continuous autonomous session (no SPI traffic, multiple 16-bit `TICKS` wraparounds): 256/256 exact replies, `0.000%` TX pulse error, turnaround `[960, 960]` clocks (`20.000 us`) — PASS.
- **Bit-rate sweep (`-8%, -7%, -6%, -5%, -3%, 0%, +3%, +5%, +6%, +7%, +8%`)** × 4 payloads × 3 sub-cycle phases + `±6%` with `±1` clock random per-edge jitter: 147/147 PASS, turnaround `20.000 us`.
- **Negative suite (107 invalid stimuli, each verified for strictly zero `REP` edges AND immediate clean recovery on a subsequent valid request):**
  - 13 out-of-spec bit rates (`-50%` to `-12%`, `+12%` to `+100%`) — PASS.
  - 21 wrong addresses (`0x5A`, `0xA4`, `0xA6`, `0x00`, `0xFF`, `0x25`, `0xB5` with valid CRC) — PASS.
  - 18 bad CRC-8 / single-bit payload flips — PASS.
  - 11 invalid sync pulse widths (`4/4`, `5/5`, `5.2/5.2`, `6.8/6.8`, `7/7`, `8/8`, `6/4`, `4/6`, `6/2`, `6/8`, `8/6` us) — PASS.
  - 7 invalid preamble lengths (`0, 1, 4, 7, 9, 12, 17` bits) — PASS.
  - 17 truncated frames & malformed EOFs (preamble/sync/data/mid-1-bit truncations, missing EOF closing edge, stuck-HIGH EOF tail, `0.5 us` and `4.0 us` EOF tails) — PASS.
  - 6 extra trailing bit frames (25-bit `0`, 25-bit `1`, 32-bit) — PASS.
  - 3 BMC phase violations (`0.75 T`, `1.25 T`, unpaired half-bit) — PASS.
  - 11 short idle glitches (`1` clk .. `10 us`, 4-pulse burst, turnaround glitch) — PASS.
- **Overlapped/pipelined 2-core test** (`Req 2` starting `40 us` after `Req 1`'s `t_end`, during `Rep 1`): both replies decoded cleanly, turnaround `20.000 us` each — PASS.

### B. Frozen 3-Core RTL Verification (`docs/cold-bmc8/test_bmc8_rtl.py`)

Run on Icarus Verilog (`PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 IMEM=sram PE_CLK_NS=20.834`), loading firmware strictly through `load_bmc8.build_frames()` over the SPI host port and asserting `CS_n == 1 && SCK == 0` continuously throughout (`15.83 ms` simulated):
- **10 positive payloads** across 4 asynchronous sub-cycle edge phases (`0, 5208, 10417, 15625 ps`): 10/10 exact, turnaround `[19.980, 19.996] us`, max TX pulse error `0.003%` — PASS.
- **Bit-rate sweep (`-7%, -6%, -3%, +3%, +6%, +7%`)**: 6/6 PASS.
- **16 negative stimuli + recovery** (wrong address, bad CRC-8, mid-data truncation, 4 invalid sync patterns, 4-bit preamble, extra trailing bit, 3 idle glitches `100 ns / 500 ns / 2 us`, 4 out-of-spec rates `±15% / ±20%`): 16/16 strictly zero `REP` edges + clean recovery — PASS.
- **Overlapped 2-core test** (`Req 2` during `Rep 1`): Rep 1 turnaround `19.987 us`, Rep 2 turnaround `19.993 us` — PASS.
- **Post-run core health:** `STATUS.halted == 0` and `STATUS.fault == 0` on Cores 0 and 1; `REP == 0`.

---

## 5. Honest ISA Friction & Documentation Notes

1. **No immediate `1` source for `IN src, 1`:** Shifting a decoded `0` into `ISR` + `CRC` takes one instruction (`in null, 1`), while shifting a constant `1` requires loading a register (`ldi r3, 1` + `in r3, 1`) because `IN` does not support `~null` (unlike `MOV`). Minor cost (1 extra word/cycle).
2. **Directive vs instruction punctuation:** Directives require whitespace without commas (`.out_pins v0 8`), whereas instructions use commas (`out pins, 8`). `docs/asm.md` documents this accurately, though it is an easy syntax slip when writing `.pasm` cold.
3. **No built-in SPI frame decoder in `tools/pe/host.py`:** `host.py` builds SPI frames (`spi_frame`, `coalesce`), while `modelhost.py` applies `(addr, data)` pairs directly. Providing `decode_frame()` / `apply_frames()` in `load_bmc8.py` cleanly supports both serialized SPI transfers and direct `pe.sim.Chip` replay from the same `build_frames()` source of truth.
4. **Profile default in Python API:** `host.load_program` and `host.pin_owner_writes` default to the 2-core `TAPEOUT` profile unless `profile=pe.profile.PKG3` is passed explicitly; `docs/asm.md` calls this out clearly.
5. **High-leverage v0.3 features:** The hardware CRC tap (`CRCCTRL` `IN_TAP`/`OUT_TAP`), `TICKS` counter, `WAIT ... timeout rN` + `jmp !t`, `flag tog`, `V0..V7` virtual pins, and `uo` output-register readback made implementing an autonomous, full-duplex-capable, cycle-exact BMC-8 transponder surprisingly clean and compact (`141` total words across 2 cores).
