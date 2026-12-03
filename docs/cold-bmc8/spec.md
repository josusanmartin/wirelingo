# Post-Freeze Protocol Challenge: BMC-8 Transponder

**Specification drafted before launching the fresh-context implementation agent** (committed to git after the agent's implementation commit; see [README.md](README.md) for full chronology).  
**Purpose:** Test post-fabrication extensibility of the frozen 3-core `ttihp27a` Wirelingo ASIC by giving a fresh-context AI agent launched by us the published ISA/assembler documentation (`docs/isa.md`, `docs/asm.md`), toolchain (`tools/pe/`), and simulation testbench (`test/`), plus this external protocol specification — with the withheld evaluation oracle (`oracle.py`) kept separate and zero edits to `src/`.

## 1. Protocol Specification: BMC-8 (250 kbit/s Bi-Phase Mark Transponder)

- **System clock:** `48.0 MHz` (`1.000 µs = 48` clocks; `20.834 ns` nominal cocotb period).
- **Pins:**
  - `REQ` (input): `ui[0]` (`P16` in Wirelingo pin numbering).
  - `REP` (output): `uo[0]` (`P8` in Wirelingo pin numbering), idle LOW (`0`), push-pull driven by the chip.
- **Autonomy requirement:** The host loads firmware over SPI, configures/enables the core(s), and then keeps the SPI host port **completely idle** (`CS_n = 1`, `SCK = 0`) for the entire test sequence. No host reads or writes occur between requests and replies.
- **Bit cell (`250 kbit/s`):**
  - Nominal bit period `T = 4.0 µs` (`192` clocks at `48 MHz`).
  - Nominal half-bit period `T/2 = 2.0 µs` (`96` clocks at `48 MHz`).
  - Receiver MUST accept sender bit-rate tolerance of at least `±6%` (`T ∈ [3.76, 4.24] µs`).
  - Transmitter MUST produce every half-bit (`2.0 µs`), full-bit (`4.0 µs`), and sync (`6.0 µs`) pulse within `±5%` of nominal.
- **Idle state:** Steady LOW (`0`) for `>= 40.0 µs`.
- **Frame wire format (both Request and Reply):**
  1. **Preamble:** 8 consecutive `1` bits starting from idle `0` with a rising edge (`0 -> 1`). Each `1` bit has a transition at the cell start and a transition at midpoint `T/2`, producing 16 alternating half-bit pulses (`2.0 µs` each: `H, L, H, L, ..., H, L`).
  2. **Sync Mark (BMC code violation):** Immediately after the 16th preamble half-bit (which is LOW), transition HIGH for **`1.5 T = 6.0 µs`** (`288` clocks), then LOW for **`1.5 T = 6.0 µs`** (`288` clocks).
  3. **Data (24 bits = 3 bytes, MSB-first within each byte, `Byte 0, Byte 1, Byte 2`):**
     - Immediately after the `6.0 µs` LOW sync half, transition HIGH to start Bit 0 (MSB of Byte 0).
     - Every bit cell begins with a mandatory transition (`prev -> !prev`).
     - Bit `1`: transitions again at midpoint (`+T/2 = 2.0 µs`) and holds until `+T = 4.0 µs`.
     - Bit `0`: no midpoint transition; holds level for the full `T = 4.0 µs`.
  4. **End-of-Frame (EOF) closing edge:**
     - Immediately after Bit 23 ends at `t_end`, emit one closing edge (`last_level -> !last_level`) so Bit 23's width is unambiguously terminated.
     - If `!last_level == 0`: stay LOW (`0`, idle begins immediately).
     - If `!last_level == 1`: hold HIGH for `0.5 T = 2.0 µs`, then fall LOW (`0`, idle begins).
- **Payload & Integrity Rule:**
  - **Request bytes:** `[ADDR, DATA, CRC8]`
    - `ADDR`: must equal `0xA5`.
    - `DATA`: arbitrary byte `0x00..0xFF`.
    - `CRC8`: standard `CRC-8/SMBUS` (`poly = 0x07`, `init = 0x00`, MSB-first, `xorout = 0x00`) over the 2 bytes `[ADDR, DATA]`.
    - Reference check values:
      - `CRC8(0xA5, 0x00) = 0x59`
      - `CRC8(0xA5, 0xFF) = 0xAA`
      - `CRC8(0x5A, 0xA5) = 0xFC`
  - **Reply rule:**
    - If and only if the request has a valid preamble/sync violation, 24 valid BMC bits, `ADDR == 0xA5`, and matching `CRC8`, transmit an autonomous BMC-8 reply on `REP`:
      - **Turnaround:** First rising edge of reply preamble occurs **`20.0 µs ± 2.0 µs`** (`[18.0, 22.0] µs`) after `t_end` (the closing edge of Bit 23 of the request).
      - **Reply bytes:** `[0x5A, DATA ^ 0xA5, CRC8(0x5A, DATA ^ 0xA5)]`.
    - On ANY invalid input (wrong address, bad CRC-8, truncated frame, invalid sync width, idle glitch, or gross out-of-spec bit rate), `REP` MUST remain **strictly LOW (`0`)**, and the receiver MUST recover cleanly to answer subsequent valid requests!

## 2. Pass Criteria (Evaluated on Withheld Suite)
1. **Zero silicon changes:** `src/` unmodified; firmware fits within the frozen 3-core 256-word/core SRAM limits (1, 2, or 3 cores allowed).
2. **Withheld Positive Suite (10 frames):** 8 diverse payloads (`0x00`, `0xFF`, `0xAA`, `0x55`, `0x81`, `0x7E`, `0x3C`, `0xC3`) + 2 sender rate-jitter cases (`-6%` and `+6%`), including back-to-back frames separated by `50 µs` idle. ALL 10 must produce independently decoded valid BMC-8 replies with exact `[0x5A, DATA^0xA5, CRC8]`, turnaround in `[18.0, 22.0] µs`, and all pulse widths within `±5%` of nominal.
3. **Withheld Negative Suite (8 fault frames + post-fault recovery):**
   - Wrong address (`0xA4` with valid CRC)
   - Single-bit CRC error (LSB flip)
   - Single-bit CRC error (MSB flip)
   - Truncated frame (drops to idle after 12 bits)
   - Missing sync violation (`1.0 T` instead of `1.5 T`)
   - Over-long sync violation (`2.5 T` instead of `1.5 T`)
   - Short idle glitch (`0.5 µs` HIGH pulse) followed `30 µs` later by a valid frame (must stay silent on glitch AND answer the following valid frame!)
   - Out-of-spec bit rate (`2.0×` too slow)
   - ALL 8 negative cases must keep `REP` strictly LOW (`0`) and NEVER wedge the transponder.
4. **Evidence levels required:** Python cycle model -> Frozen 3-core RTL (cocotb @ 48 MHz) -> Packaged `ttihp27a` gate-level netlist (functional AND slow-corner SDF @ 48 MHz).
5. **Honest disclosure:** Record exact core count, instruction words per core, implementation wall time, independent decoder script, and any failures/revisions or edge-case limits observed.
