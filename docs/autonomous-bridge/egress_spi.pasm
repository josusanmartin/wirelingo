; Autonomous 3-Core Protocol Firewall & Translator — Core 2: SPI Mode 0 Egress Forwarder
; System clock: 50.0 MHz (CLKDIV = 1 -> 1 tick = 1 clock = 20.0 ns)
;
; Egress SPI Mode 0 (CPOL=0, CPHA=0, MSB-first) on uo[0..2]:
;   CS_n = uo0 (P8, active LOW, initialized HIGH via PIN_OUT before core start)
;   SCK  = uo1 (P9, side-set 1, exact 2.500 MHz = 200 ns LOW / 200 ns HIGH)
;   MOSI = uo2 (P10, out_pins 1, 100..200 ns setup before SCK rise, 200 ns hold)
;
; Egress 24-bit frame: [TAG_ADDR, DATA, CRC8_SMBUS([TAG_ADDR, DATA])]
;   Byte 2 (CRC8_SMBUS) is generated live on-the-fly by Core 2's hardware CRC-8
;   OUT_TAP while clocking Bytes 0 and 1, with zero inter-byte SCK jitter.
;
; Inter-core ingress (zero external pins, zero host SPI):
;   V4..V7 (P28..P31, owned by Core 1) + Flag F1
;
; Host register setup required (handled by load_bridge.py):
;   CRCCTRL (core 2) = 0x00270007  (poly=0x07, width=8, OUT_TAP=1)
;   POLY_HI (core 2) = 0x00000000
;   PIN_OUT = 0x00000100 (uo0 / CS_n idles HIGH = 1)
;   PIN_OWNER: P8..P10 -> Core 2
;
; Register map (observable post-run via host SPI debug readback):
;   r2 = TX_FRAME_COUNT (SPI frames transmitted)

.program egress_spi
.clkdiv 1
.side_set 1
.shift_in right
.shift_out left
.in_pins v4
.out_pins uo2 1
.side_pins uo1

.define CS_N          uo0

.wrap_target
spi_idle:
    wait 1 flag 1 clear   side 0    ; sleep with CS_n=1, SCK=0 until Core 1 sets F1
    in pins, 4            side 0    ; read V4..V7 = DATA[3:0]
    in pins, 4            side 0    ; read V4..V7 = DATA[7:4]
    in pins, 4            side 0    ; read V4..V7 = TAG_ADDR[3:0]
    in pins, 4            side 0    ; read V4..V7 = TAG_ADDR[7:4] -> ISR[31:16] = {TAG_ADDR, DATA}

    mov osr, isr          side 0    ; OSR[31:16] = {TAG_ADDR, DATA}
    mov crc, null         side 0    ; init egress hardware CRC-8/SMBUS = 0x00
    pin CS_N, lo          side 0    ; assert CS_n LOW (cut-through egress begins!)
    ldi r0, 1             side 0    ; pass 1: 16 payload bits (feeding HW CRC-8 OUT_TAP)
    ldi r1, 15            side 0    ; 16 bits (15 down to 0)
    add r2, 1             side 0    ; TX_FRAME_COUNT++

spi_bit_out:
    out pins, 1           side 0 [9] ; SCK=0 (200 ns), drive MOSI, update HW CRC-8 tap
spi_bit_rise:
    jmp r1--, spi_bit_out side 1 [9] ; SCK=1 (200 ns), downstream slave samples MOSI

    ; Pass transition (exactly 10 clocks = 200 ns SCK LOW, zero clock jitter!)
    jmp !r0, spi_done     side 0    ; clk 0: SCK falls; if pass 2 done -> deassert CS_n
    in crc, 8             side 0    ; clk 1: ISR[31:24] = CRC8_SMBUS([TAG_ADDR, DATA])
    mov osr, isr          side 0    ; clk 2: OSR[31:24] = CRC8
    ldi r1, 7             side 0    ; clk 3: 8 CRC bits (7 down to 0)
    ldi r0, 0             side 0    ; clk 4: pass 2 -> finish after CRC byte
    out pins, 1           side 0 [3] ; clk 5..8: drive CRC[7] (100 ns setup before SCK rise)
    jmp spi_bit_rise      side 0    ; clk 9 -> SCK rises at clk 10 (exact 200 ns LOW!)

spi_done:
    nop                   side 0 [3] ; hold CS_n LOW for 100 ns after final SCK fall
    pin CS_N, hi          side 0    ; deassert CS_n HIGH
    jmp spi_idle          side 0
.wrap
