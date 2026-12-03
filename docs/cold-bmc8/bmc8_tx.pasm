; BMC-8 Autonomous Transponder — Cycle-Exact Transmitter (Core 1)
; System clock: 48.0 MHz (CLKDIV = 1 -> 1 tick = 1 clock = 20.833 ns)
;
; Pins:
;   REP (output): uo0 (P8)  — BMC-8 reply stream, idle LOW (0), push-pull
;   V0..V7 (in):  P24..P31  — 8-bit reply byte 1 (DATA ^ 0xA5) from Core 0
; Flags:
;   F0 (shared):  waits for F0 == 1 (set by Core 0), clears F0 on wakeup
;
; Host register setup required (not set by .pasm directives):
;   CRCCTRL (core 1) = 0x00270007  (CRC-8/SMBUS: poly=0x07, width=8, OUT_TAP=1)
;   POLY_HI (core 1) = 0x00000000
;   PIN_OWNER: P8 owned by core 1
;   PIN_OUT = 0 (REP idles LOW from reset)
;
; Pulse timing (exact 0.00% nominal error at 48.0 MHz):
;   Half-bit (0.5 T):  96 clocks = 2.000 us
;   Full-bit (1.0 T): 192 clocks = 4.000 us
;   Sync half (1.5 T): 288 clocks = 6.000 us

.program bmc8_tx
.clkdiv 1
.shift_in left
.shift_out left
.in_pins v0

.define REP           uo0
.define REPLY_ADDR    0x5A

.wrap_target
tx_idle:
    wait 1 flag 0 clear             ; sleep with REP = 0 until Core 0 sets F0

    ; --- Preamble Pulse 1 (H: exact 96 clocks) ---
    ; Drive rising edge immediately, prepare [0x5A, DATA^0xA5] during Pulse 1!
    pin REP, hi                     ; clk 0: REP -> 1
    mov r0, pins                    ; clk 1: read V0..V7 = DATA ^ 0xA5
    and r0, 0xFF                    ; clk 2: isolate low 8 bits
    ldi r1, REPLY_ADDR              ; clk 3: r1 = 0x5A
    shl r1, 8                       ; clk 4: r1 = 0x5A00
    or  r1, r0                      ; clk 5: r1 = {0x5A, DATA ^ 0xA5}
    mov isr, null                   ; clk 6
    in  r1, 16                      ; clk 7: ISR = {16'b0, 0x5A, DATA ^ 0xA5}
    in  null, 16                    ; clk 8: ISR = {0x5A, DATA ^ 0xA5, 16'b0}
    mov osr, isr                    ; clk 9: OSR = {0x5A, DATA ^ 0xA5, 16'b0}
    mov crc, null                   ; clk 10: init CRC-8/SMBUS = 0x00
    ldi r2, 14                      ; clk 11: 15 remaining preamble pulses (Pulses 2..16)
    nop [83]                        ; clk 12..95 (84 clks) -> total Pulse 1 = 96 clks

    ; --- Preamble Pulses 2..16 (15 pulses: L, H, ..., H, L; each exact 96 clocks) ---
tx_pre:
    pin REP, toggle [94]            ; clk 0..94 (95 clks)
    jmp r2--, tx_pre                ; clk 95 (1 clk) -> total = 96 clks/pulse

    ; --- Sync Mark: H for 288 clocks (6.0 us), L for 288 clocks (6.0 us) ---
    pin REP, hi [143]               ; clk 0..143 (144 clks)
    nop [143]                       ; clk 144..287 (144 clks) -> Sync H = 288 clks
    pin REP, lo [143]               ; clk 0..143 (144 clks)
    ldi r2, 15                      ; clk 144 (1 clk): 16 bits [Byte 0, Byte 1]
    ldi r3, 1                       ; clk 145 (1 clk): pass 1 -> send CRC8 next
    nop [140]                       ; clk 146..286 (141 clks)
    jmp tx_bit_loop                 ; clk 287 (1 clk) -> Sync L = 288 clks

    ; --- Data: 16 payload bits (feeding hardware CRC tap) + 8 CRC-8 bits ---
tx_loop_pad:
    nop [9]                         ; clk 182..191 (10 clks) -> falls into clk 192
tx_bit_loop:
    pin REP, toggle                 ; clk 0: mandatory bit-cell start transition
    out r0, 1                       ; clk 1: shift MSB into r0 & feed hardware CRC tap
    jmp !r0, tx_zero                ; clk 2: branch if bit == 0
    ; Bit '1': midpoint transition at clk 96
    nop [92]                        ; clk 3..95 (93 clks)
    pin REP, toggle [83]            ; clk 96..179 (84 clks) -> 1st half = 96 clks
    jmp tx_bit_done                 ; clk 180 (1 clk) -> lands at clk 181
tx_zero:
    ; Bit '0': hold level for full 192 clocks
    nop [177]                       ; clk 3..180 (178 clks) -> falls into clk 181
tx_bit_done:
    jmp r2--, tx_loop_pad           ; clk 181 (1 clk): next bit if r2 != 0

    ; Pass transition (clk 182..191 = exactly 10 clocks to next cell boundary!)
    jmp !r3, tx_eof                 ; clk 182 (1 clk): pass 2 done -> emit EOF
    mov r1, crc                     ; clk 183 (1 clk): capture CRC8(0x5A, DATA^0xA5)
    mov isr, null                   ; clk 184 (1 clk)
    in  r1, 8                       ; clk 185 (1 clk): ISR[7:0] = CRC8
    in  null, 24                    ; clk 186 (1 clk): ISR[31:24] = CRC8
    mov osr, isr                    ; clk 187 (1 clk): OSR = {CRC8, 24'b0}
    ldi r2, 7                       ; clk 188 (1 clk): 8 CRC bits (7 down to 0)
    ldi r3, 0                       ; clk 189 (1 clk): pass 2 -> EOF after CRC
    nop                             ; clk 190 (1 clk): exact alignment pad
    jmp tx_bit_loop                 ; clk 191 (1 clk) -> Bit 16 starts at clk 192!

    ; --- EOF Closing Edge (at exact clk 192 of Bit 23) ---
tx_eof:
    nop [8]                         ; clk 183..191 (9 clks)
    pin REP, toggle                 ; clk 192: closing edge (last_level -> !last_level)
    jmp !pin REP, tx_idle           ; clk 193: if !last_level == 0, stay LOW & finish!
    nop [93]                        ; clk 194..287 (94 clks) -> hold HIGH for 96 clks
    pin REP, lo                     ; clk 288: fall LOW (exact 2.0 us EOF HIGH tail)
    jmp tx_idle                     ; return to idle with REP = 0
.wrap
