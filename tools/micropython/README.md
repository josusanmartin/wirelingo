# Wirelingo Tiny Tapeout Demo Board Bring-Up & BIST Kit (`tools/micropython/`)

This directory holds the MicroPython host drivers and Day-1 silicon bring-up toolkit
for running the **3-core 8×4 `ttihp27a` Wirelingo ASIC** (`ID = 0x50453303`) on the
Tiny Tapeout RP2040 / RP2350 demo board.

## Files

| File | Role |
|---|---|
| [tt_bringup_kit.py](tt_bringup_kit.py) | **Single-file Day-1 Bring-Up & 6-stage BIST kit** (`connect()`, `probe()`, `bist()`, `load_preset()`, `format_report()`). Works identically on RP2040/RP2350 MicroPython and CPython. |
| [protoemu.py](protoemu.py) | Core SPI host-port driver (`ProtoEmu`: bit-bang default + optional `machine.SoftSPI` + pluggable transport). |
| [quad_spi.py](quad_spi.py) & [pio_quad.py](pio_quad.py) | Opt-in RP2 PIO/DMA 4-bit Quad-SPI transport (up to 4× host bandwidth). |
| [bringup.py](bringup.py) | Full-featured protocol bring-up helpers (`uart_loopback`, `three_cores`, `usb_enum`, `uart_capture`, etc.) using [protoemu_fw.py](protoemu_fw.py) & [protoemu_fw3.py](protoemu_fw3.py). |

---

## Step-by-Step Day-1 Silicon Bring-Up (Tiny Tapeout Demo Board)

### 1. Copy the Minimal Day-1 Files to the Board

Copy just **two files** onto the RP2040 / RP2350 MicroPython filesystem (e.g. with `mpremote`):

```sh
mpremote fs cp tools/micropython/protoemu.py :protoemu.py
mpremote fs cp tools/micropython/tt_bringup_kit.py :tt_bringup_kit.py
```

*(Optional: copy `quad_spi.py` and `pio_quad.py` as well to run Stage 6 Quad-SPI BIST on the board.)*

### 2. Verify DIP Switches & Power

Before opening the MicroPython REPL:
- Ensure DIP switches on **`ui[7:5]`** (`CS_n`, `SCK`, `MOSI`) are **OFF** so the RP2040/RP2350 has sole control of the host SPI port.
- Leave `uio[7:0]` unconnected for initial zero-wiring BIST.

### 3. Probe Silicon & Run the 6-Stage Hardware BIST

Open the board REPL (`mpremote repl`) and run:

```python
import tt_bringup_kit as kit

# 1. Select tt_um_josusanmartin_protoemu, set 48 MHz clock, reset cleanly, verify ID 0x50453303
pe = kit.connect(clock_hz=48_000_000)

# 2. Run the structured 6-stage Built-In Self-Test (zero external wiring required!)
res = kit.bist(pe)
print(res["report"])
```

What `bist(pe)` tests on silicon:

| Stage | Test | What It Proves on Real Silicon |
|---|---|---|
| **Stage 1** | ID & Register Readback | Host SPI port (`ui[7:5]`/`uo[7]`), chip ID `0x50453303` (3 cores, 3 banks, v0.3), `CTRL`, `STATUS`, `R0..R3` across all 3 cores, and `FLAGS_SET`/`FLAGS_CLR`. |
| **Stage 2** | **3×256 SRAM Pattern BIST** | Writes & reads back **every single word of all 3 physical 256×32 SRAM macros** (`768` words = `24,576` bits) with 4 complementary bank-distinct patterns (`checkerboard`, `checkerboard_inv`, `addr_unique`, `addr_unique_inv`) via a 6-word v0.3 `MOV OSR, [r0]` table-read stub (Pass A covers `0..249`; Pass B relocates the stub to `0..5` and covers `250..255`). Drives **both `0` and `1` on every bit (`0..31`) of every word**, validates pairwise bank-distinguishing signatures at every address by default, and writes all 3 banks in alternating directions before reading back — catching stuck-at-0, stuck-at-1, intra-bank address faults, and bidirectional cross-bank aliasing across all 24,576 bits. |
| **Stage 3** | 3-Core ALU + FIFO Proof | Launches Core 0, Core 1, and Core 2 in parallel with distinct TX FIFO inputs, exercising `ADD`, `XOR`, `SHR`, `SUB`, `IN`, and RX FIFO readback independently across all 3 cores. |
| **Stage 4** | Hardware CRC-32 IEEE | Runs Core 0's 32-bit hardware CRC tap (`poly=0x04C11DB7`, `POLY_HI=0x04C1`, `OUT_TAP=1`, `::crc`, `~isr`) on `b"123456789"` and verifies exact `0xCBF43926`. |
| **Stage 5** | Cross-Core Flags & `V0..V7` | Streams 4 complementary bytes (`0xAA`, `0x55`, `0xA5`, `0x3C`) across internal virtual pins `V0..V7` (`P24..P31`) and global flags `F0 → F1 → F2` through Cores `0 → 1 → 2`. |
| **Stage 6** | Quad-SPI Mode & Burst *(opt-in)* | When `quad=True` is passed with a Quad-SPI transport, enables `HOSTCFG.QUAD_EN`, runs 4-bit incremental & fixed FIFO burst writes/reads, always rolls back `HOSTCFG = 0` + transport in a `try / finally` block (including on partial-enable exceptions), and verifies a genuine 1-bit SPI `A_ID` readback (over bit-bang GPIO with any attached quad transport detached, or via explicit `onebit_transport` / `onebit_verify`). |

### 4. Optional: Enable Stage 6 Quad-SPI BIST (RP2350 + MicroPython 1.26)

> **Pin-mux ordering note:** Do **not** construct or activate `QuadSPI` before `bist()` starts — Stages 1–5 use 1-bit GPIO bit-bang on `ui[7:5]`/`uo[7]`. Create `QuadSPI` only inside `quad_enable`, and close the PIO state machine + restore GPIO pin control inside `quad_disable` **before** Stage 6's post-quad 1-bit ID check runs. *(Board-level RP2040/RP2350 PIO/DMA pin-mux interoperability awaits returned physical silicon.)*

```python
from machine import Pin
from quad_spi import QuadSPI

qbus_holder = [None]

def en_quad(drv):
    # Acquire PIO/DMA pins only when entering Stage 6 (never during Stages 1-5)
    qbus = QuadSPI.from_tt(drv.tt, sm_id=0, sck_hz=6_000_000)
    qbus_holder[0] = qbus
    drv.transport = qbus
    qbus.enable_quad()

def dis_quad(drv):
    # Detach transport, release PIO state machine & DMA, and restore GPIO control
    # BEFORE Stage 6 executes its post-quad 1-bit A_ID verification read.
    drv.transport = None
    qbus = qbus_holder[0]
    if qbus is not None:
        qbus_holder[0] = None
        out_gpios = qbus.out_gpio
        qbus.close()
        for gpio_num in out_gpios:
            Pin(gpio_num, Pin.OUT, value=0)
    drv.tt.ui_in.value = 0x80

res = kit.bist(pe, quad=True, quad_enable=en_quad, quad_disable=dis_quad)
print(res["report"])
```

### 5. Run Interactive Day-1 Smoke Presets

```python
kit.load_preset(pe, "blink")         # toggles uo[0] (~22.89 Hz full cycle at 48 MHz, clkdiv=0xFFFF00)
kit.load_preset(pe, "uart_hello")    # 115200 8N1 "Hello, Wirelingo!\r\n" on uo[0]
kit.load_preset(pe, "spi_ping")      # zero-wiring SPI Mode 0 loopback on V0/V1 (chunked for arbitrary payload length; loopback=False for uo0..uo2/ui0)
kit.load_preset(pe, "crc32_check")   # on-chip HW CRC-32 IEEE check ("123456789" -> 0xCBF43926)
```

---

## Host Simulation Verification (CPython & Unix MicroPython)

> **Evidence boundary:** Verified on the Python cycle model (`pe.sim.Chip`) and Unix MicroPython 1.22.1; not yet run on a physical RP2040/RP2350 demo board (awaiting returned silicon).

Every BIST stage, preset, and fault-injection case (Stage 1 ID/CTRL/STATUS/R0..R3/FLAGS faults including `expected_id=None`, stuck-at-0 and stuck-at-1 SRAM faults in both Pass A and Pass B, empty/partial pattern rejection, 3-bank physical aliasing, Stage 3 ALU mismatch, CRC-32 mismatch, stuck virtual pin, partial Quad-SPI enable rollback, 32-byte chunked `spi_ping`, and `crc32_check(start=False)`) is verified against the 3-core `PKG3` cycle model:

```sh
pytest test/model/test_tt_bringup_kit.py
```
