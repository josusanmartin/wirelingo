; BMC-8 Autonomous Transponder — Receiver & Validator (Core 0)
; System clock: 48.0 MHz (CLKDIV = 1 -> 1 tick = 1 clock = 20.833 ns)
;
; Pins:
;   REQ (input):  ui0 (P16) — BMC-8 request stream, idle LOW (>= 40 us)
;   V0..V7 (out): P24..P31  — 8-bit reply DATA^0xA5 handoff to Core 1 (TX)
; Flags:
;   F0 (shared):  set by Core 0 at exact turnaround target to trigger Core 1 TX
;   F1 (local):   expected current REQ level (1 = HIGH wait for 0; 0 = LOW wait for 1)
;
; Host register setup required (not set by .pasm directives):
;   CRCCTRL (core 0) = 0x00170007  (CRC-8/SMBUS: poly=0x07, width=8, IN_TAP=1)
;   POLY_HI (core 0) = 0x00000000
;   PIN_OWNER: P24..P31 owned by core 0 (default), P8 owned by core 1
;   FLAGS_CLR = 0xFF, PIN_OUT = 0, SYNC_BYPASS = 0

.program bmc8_rx
.clkdiv 1
.shift_in left
.shift_out left
.out_pins v0 8
.in_pins ui0

.define REQ           ui0

; Nominal 48 MHz pulse widths:
;   0.5 T = 2.0 us =  96 clks  -> accept [ 86, 106] (+/-10.4%, >= +/-6% + sync/jitter margin)
;   1.0 T = 4.0 us = 192 clks  -> accept [172, 212] (+/-10.4%)
;   1.5 T = 6.0 us = 288 clks  -> accept [258, 318] (+/-10.4%)
; Clean forbidden deadbands between classes: <86, 107..171, 213..257, >318 all rejected.
.define MIN_HALF      86
.define MAX_HALF_P1   107
.define MIN_FULL      172
.define MAX_FULL_P1   213
.define MIN_SYNC      258
.define MAX_SYNC_P1   319

; WAIT timeout budgets (exceed upper bound so in-range pulses never spuriously time out,
; while truncated frames or stuck lines abort within <= 7 us).
.define TO_HALF       114
.define TO_FULL       220
.define TO_SYNC       326

; Quiet LOW drain after any rejected/aborted frame: 336+1 = 337 clocks = 7.02 us
; (> max sync pulse 6.65 us, so cannot false-lock mid-burst, yet recovers << 40 us idle).
.define IDLE_QUIET    336

; Protocol constants
.define ADDR_EXPECT   0xA5
.define DATA_XOR      0xA5

; Turnaround calibration:
;   External t_end -> pins_in[16] (2-flop sync): ~2 clocks (1..2 clks async)
;   t_end to wait timeout completion:            TARGET_TRIG + 5 clocks
;   timeout -> jmp !t -> mov pins -> flag set 0: +3 clocks (F0 latches at +8)
;   Core 1 wait 1 flag 0 clear -> pin REP, hi:   +2 clocks (uo[0] rises at +11)
;   Total external turnaround = TARGET_TRIG + 13 clocks -> 947 + 13 = 960 clks = 20.000 us!
.define TARGET_TRIG   947

.wrap_target
rx_boot:
    wait 0 pin REQ                  ; at boot, ensure REQ is LOW before arming
    jmp rx_armed

rx_reset:
    wait 0 pin REQ                  ; on abort, wait for REQ to return LOW
    ldi r3, IDLE_QUIET
    wait 1 pin REQ timeout r3       ; require >= 7.02 us of continuous LOW
    jmp !t, rx_reset                ; any glitch or burst edge resets the drain

rx_armed:
    ; --- Phase 1: Preamble (8 consecutive '1' bits = 16 alternating 2.0 us half-bits) ---
    wait 1 pin REQ                  ; rising edge starting Preamble Pulse 1 (H)
    mov r0, ticks                   ; r0 = t_edge + 1
    flag set 1                      ; F1 = 1 (line is HIGH; expect falling edge next)
    ldi r1, 15                      ; 16 half-bit pulses (15 down to 0)
pre_loop:
    ldi r3, TO_HALF
    call meas_pulse                 ; r2 = pulse width (clks), updates r0 & toggles F1
    cmp r2, MIN_HALF
    jmp c, rx_reset                 ; < 86 clks
    cmp r2, MAX_HALF_P1
    jmp !c, rx_reset                ; >= 107 clks
    jmp r1--, pre_loop

    ; --- Phase 2: Sync Mark (1.5 T HIGH = 6.0 us, then 1.5 T LOW = 6.0 us) ---
    ; F1 is now 1 (16th preamble pulse ended with rising edge starting Sync H)
    ldi r3, TO_SYNC
    call meas_pulse                 ; Sync H
    cmp r2, MIN_SYNC
    jmp c, rx_reset
    cmp r2, MAX_SYNC_P1
    jmp !c, rx_reset

    ; F1 is now 0 (Sync H fell; expect rising edge starting Data Bit 0)
    ldi r3, TO_SYNC
    call meas_pulse                 ; Sync L
    cmp r2, MIN_SYNC
    jmp c, rx_reset
    cmp r2, MAX_SYNC_P1
    jmp !c, rx_reset

    ; --- Phase 3: Data (24 BMC bits MSB-first: ADDR, DATA, CRC8) ---
    ; F1 is now 1 (Sync L ended with rising edge starting Bit 0)
    mov isr, null                   ; clear ISR (and ISR_CNT = 0)
    mov crc, null                   ; init CRC-8/SMBUS = 0x00
    ldi r1, 23                      ; 24 data bits (23 down to 0)
data_loop:
    ldi r3, TO_FULL
    call meas_pulse                 ; first pulse of bit cell
    cmp r2, MIN_HALF
    jmp c, rx_reset                 ; < 86 clks -> glitch / too fast
    cmp r2, MAX_HALF_P1
    jmp c, bit_one                  ; 86..106 clks -> first half of bit '1'
    cmp r2, MIN_FULL
    jmp c, rx_reset                 ; 107..171 clks -> forbidden deadband
    cmp r2, MAX_FULL_P1
    jmp !c, rx_reset                ; >= 213 clks -> too slow / truncated
    in null, 1                      ; valid '0' bit -> shift 0 into ISR & CRC tap
    jmp bit_next

bit_one:
    ldi r3, TO_HALF
    call meas_pulse                 ; second half of bit '1' must also be 86..106 clks
    cmp r2, MIN_HALF
    jmp c, rx_reset
    cmp r2, MAX_HALF_P1
    jmp !c, rx_reset
    ldi r3, 1
    in r3, 1                        ; valid '1' bit -> shift 1 into ISR & CRC tap

bit_next:
    jmp r1--, data_loop

    ; --- Phase 4: Validate CRC-8, ADDR, EOF tail, and quiet turnaround ---
    ; Right now: r0 = t_end + 1 (Bit 23 closing edge), F1 = !last_level,
    ;            CRC = residue over all 24 bits (must be 0), ISR[23:0] = {ADDR, DATA, CRC8}.
    mov r2, crc
    jmp r2, rx_reset                ; nonzero CRC residue -> invalid frame

    mov osr, isr                    ; OSR = {8'b0, ADDR, DATA, CRC8}
    out null, 8                     ; discard top 8 zero bits
    out r2, 8                       ; r2 = ADDR
    cmp r2, ADDR_EXPECT
    jmp !z, rx_reset                ; ADDR != 0xA5 -> ignore
    out r1, 8                       ; r1 = DATA
    xor r1, DATA_XOR                ; r1 = DATA ^ 0xA5 (reply byte 1)

    ; Verify EOF closing tail (preserving r0 = t_end + 1!)
    jmp !f 1, eof_low               ; if !last_level == 0, line is already LOW
    ldi r3, TO_HALF
    wait 0 pin REQ timeout r3       ; !last_level == 1: must hold HIGH for 0.5 T then fall
    mov r2, ticks
    jmp t, rx_reset                 ; stuck HIGH -> invalid
    sub r2, r0                      ; exact width of EOF HIGH tail
    cmp r2, MIN_HALF
    jmp c, rx_reset                 ; < 86 clks -> glitch
    cmp r2, MAX_HALF_P1
    jmp !c, rx_reset                ; >= 107 clks -> extra '0' bit or malformed EOF

eof_low:
    ; Wait remaining turnaround ticks until t_end + 20.0 us while verifying REQ stays LOW
    mov r2, ticks                   ; current tick count
    sub r2, r0                      ; elapsed clocks since t_end + 1 (mod 2^16)
    ldi r3, TARGET_TRIG
    sub r3, r2                      ; remaining clocks to wait before trigger
    wait 1 pin REQ timeout r3       ; timeout expires cleanly (T=1) iff REQ stays LOW
    jmp !t, rx_reset                ; any edge during turnaround -> extra trailing bits!

    ; Trigger autonomous reply on Core 1!
    mov pins, r1                    ; drive V0..V7 = DATA ^ 0xA5
    flag set 0                      ; wake Core 1 TX (F0 = 1)
    jmp rx_armed                    ; REQ was already steady LOW for >= 17.5 us

; --- Subroutine: measure one pulse width in exact clocks ---
; In:  r0 = t_prev (prev_edge + 1), r3 = timeout budget, F1 = expected current REQ level
; Out: r2 = exact width (clks), r0 = t_now (new_edge + 1), F1 toggled
; On timeout: jumps directly to rx_reset (safe: no stack in Wirelingo ISA).
meas_pulse:
    jmp f 1, mp_hi
    wait 1 pin REQ timeout r3
    mov r2, ticks                   ; always edge_cycle + 1
    jmp mp_done
mp_hi:
    wait 0 pin REQ timeout r3
    mov r2, ticks                   ; always edge_cycle + 1
mp_done:
    jmp t, rx_reset
    flag tog 1
    mov r3, r2
    sub r2, r0
    mov r0, r3
    ret
.wrap
