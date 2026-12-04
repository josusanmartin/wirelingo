; Autonomous 3-Core Protocol Firewall & Translator — Core 0: Framed UART Ingress & HW CRC-8 Verifier
; System clock: 50.0 MHz (CLKDIV = 1 -> 1 tick = 1 clock = 20.0 ns)
;
; Wire protocol (ui0 = P16, idle HIGH):
;   1,000,000 baud 8N1 (50 clocks = 1.000 us per bit)
;   4-byte framed packet: [SYNC=0xA5, ADDR, DATA, CRC8_SMBUS([0xA5, ADDR, DATA])]
;
; Hardware CRC-8/SMBUS (configured by host via CRCCTRL / POLY_HI):
;   POLY = 0x07, WIDTH = 8, INIT = 0x00, OUT_TAP = 1, IN_TAP = 0
;   Each received 8N1 byte is shifted LSB-first into ISR[31:24], copied to OSR,
;   and shifted MSB-first (8 x `out null, 1`) through the hardware CRC-8 tap
;   during the 50-clock window between Bit 7 and the Stop Bit. Over a valid
;   4-byte frame the hardware CRC residue equals 0x00.
;
; Inter-core handoff to Core 1 (zero external pins, zero host SPI):
;   V0..V3 (P24..P27, owned by Core 0): 4-nibble synchronous burst {ADDR[7:4], ADDR[3:0], DATA[7:4], DATA[3:0]}
;   Flag F0: asserted by Core 0 once nibble 0 is driven on V0..V3
;
; Audit output:
;   CRC_ERR (uo4 = P12, owned by Core 0): 200 ns (10-clock) HIGH pulse on CRC-8
;   mismatch, stop-bit framing error, or truncated-packet timeout.
;
; Host register setup required (handled by load_bridge.py):
;   CRCCTRL (core 0) = 0x00270007  (poly=0x07, width=8, OUT_TAP=1)
;   POLY_HI (core 0) = 0x00000000
;   PIN_OWNER: P24..P27 & P12 -> Core 0; P28..P31 & P11 -> Core 1; P8..P10 -> Core 2

.program ingress_rx
.clkdiv 1
.shift_in right
.shift_out left
.in_pins ui0
.out_pins v0 4

.define RX            ui0
.define CRC_ERR       uo4
.define SYNC_BYTE     0xA5
.define INTERBYTE_TO  200           ; 4.0 us inter-byte timeout (aborts truncated frames)

.wrap_target
rx_sync:
    wait 1 pin RX                   ; ensure idle HIGH before arming for start bit
    mov crc, null                   ; init hardware CRC-8/SMBUS = 0x00
    call rx_byte_sync               ; Byte 0 -> r3 (updates HW CRC-8)
    cmp r3, SYNC_BYTE
    jmp !z, rx_sync                 ; bad-SYNC noise: ignore silently & resync

    ldi r3, INTERBYTE_TO
    call rx_byte_to                 ; Byte 1 (ADDR) -> r3
    mov r0, r3                      ; r0 = ADDR

    ldi r3, INTERBYTE_TO
    call rx_byte_to                 ; Byte 2 (DATA) -> r3
    mov r1, r3                      ; r1 = DATA

    ldi r3, INTERBYTE_TO
    call rx_byte_to                 ; Byte 3 (CRC8_SMBUS) -> r3

    mov r2, crc                     ; residue over [SYNC, ADDR, DATA, CRC8]
    jmp r2, rx_crc_err              ; nonzero residue -> drop frame silently on SPI

    ; Pack {ADDR, DATA} into OSR[31:16] via right-shift ISR (2 instructions)
    in r1, 8                        ; ISR[31:24] = DATA
    in r0, 8                        ; ISR[31:16] = {ADDR, DATA}
    mov osr, isr                    ; OSR[31:16] = {ADDR, DATA}

    ; Cycle-exact 4-nibble handoff to Core 1 over V0..V3 + Flag F0 (7 clocks = 140 ns)
    out pins, 4                     ; t+0: V0..V3 = ADDR[7:4] (visible t+1)
    flag set 0                      ; t+1: F0 = 1 (Core 1 wakes at t+2)
    nop                             ; t+2: hold ADDR[7:4] steady for Core 1 read at t+3
    out pins, 4                     ; t+3: V0..V3 = ADDR[3:0] (Core 1 reads ADDR[7:4])
    out pins, 4                     ; t+4: V0..V3 = DATA[7:4] (Core 1 reads ADDR[3:0])
    out pins, 4                     ; t+5: V0..V3 = DATA[3:0] (Core 1 reads DATA[7:4])
    jmp rx_sync                     ; t+6: re-arm 12 clocks before stop bit ends

rx_crc_err:
    pin CRC_ERR, hi [9]             ; 10-clock (200 ns) CRC/framing error audit pulse
    pin CRC_ERR, lo
    jmp rx_sync

; --- Receive Byte 0 (blocking wait for start bit, 1.000 Mbit/s = 50 clks/bit) ---
rx_byte_sync:
    wait 0 pin RX                   ; t = 0: falling edge of start bit
    nop                             ; t = 1: align with rx_byte_to
    jmp rx_byte_body                ; t = 2 -> body starts at t = 3

; --- Receive Bytes 1..3 (with inter-byte timeout in r3) ---
rx_byte_to:
    wait 0 pin RX timeout r3        ; t = 0: start bit or timeout
    jmp t, rx_crc_err               ; t = 1: truncated packet -> pulse CRC_ERR & resync
    nop                             ; t = 2: align with rx_byte_sync -> body at t = 3

rx_byte_body:
    nop [21]                        ; t = 3..24 -> arrive at t = 25 (0.5 T start center)
    jmp pin RX, rx_sync             ; t = 25: reject start glitch (< 500 ns)
    mov isr, null                   ; t = 26: clear ISR
    ldi r2, 7 [47]                  ; t = 27..74 -> arrive at t = 75 (1.5 T = Bit 0 center)

rx_bit_loop:
    in pins, 1                      ; t = 75 + 50*k: sample Bit k (LSB first -> ISR[31:24])
    jmp !r2, rx_b7_done             ; t = 76 + 50*k: exit right after Bit 7 at t = 426
    sub r2, 1 [46]                  ; t = 77..123 + 50*k (47 clks)
    jmp rx_bit_loop                 ; t = 124 + 50*k -> next bit at 125 + 50*k

rx_b7_done:                         ; arrives at t = 427 (48 free clocks before Stop Bit!)
    mov osr, isr                    ; t = 427: OSR[31:24] = received byte
    out r3, 8                       ; t = 428: extract byte into r3 (count=8 -> no CRC tap)
    mov osr, isr                    ; t = 429: reload OSR for 1-bit MSB-first HW CRC tap
    out null, 1                     ; t = 430: feed bit 7
    out null, 1                     ; t = 431: feed bit 6
    out null, 1                     ; t = 432: feed bit 5
    out null, 1                     ; t = 433: feed bit 4
    out null, 1                     ; t = 434: feed bit 3
    out null, 1                     ; t = 435: feed bit 2
    out null, 1                     ; t = 436: feed bit 1
    out null, 1                     ; t = 437: feed bit 0
    nop [36]                        ; t = 438..474 (37 clks) -> arrive at t = 475 (9.5 T stop center)
    jmp !pin RX, rx_crc_err         ; t = 475: verify Stop Bit == 1 (framing check)
    ret                             ; t = 476: return to caller at t = 477
.wrap
