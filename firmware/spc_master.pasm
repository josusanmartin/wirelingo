; SPC (Short PWM Code) master for Hall sensors such as the TLE4998C: the
; trigger pulse, then the sensor's SENT-like frame measured edge to edge,
; scaled by its own synchronisation period, CRC-checked. One core.
;
; Pin: SPC (define; also IN_BASE), one bidirectional pad (P0-P7) in open-drain
; mode (OD_MASK) with the line's pull-up to the 3.3 V supply (the data sheet
; allows the receiver's supply; 2.2 kohm in its application circuit). The
; host writes the pad's PIN_OUT bit to 1 (released) and only then sets its
; OD_MASK bit: in the other order the pad pulls the line low in between, and
; a sensor can take that for a trigger.
;
; Tick = 1/6 us (CLKDIV 8 at 48 MHz): 18 ticks per nominal 3 us unit time.
; CRCCTRL must be 0x13000D (width 4, polynomial x^4 + x^3 + x^2 + 1, IN_TAP).
;
; Host protocol. TX FIFO, one word per trigger: [15:0] = L, the line is held
; low for L + 2 ticks (the low time selects the sensor or the range and is
; the host's to choose and to scale once the sensor's unit time is known);
; [31:16] = N, the nibbles that follow the synchronisation period: status,
; the data nibbles (3 to 6, as the sensor is programmed) and the CRC, N <= 8.
; RX FIFO, two words per trigger:
;   1. the N nibbles, the first received (status) highest, the CRC in [3:0]
;   2. [15:0] the synchronisation period (56 unit times) in ticks, 0 if none;
;      [19:16] the result:
;        0 good: every nibble 12 to 27 unit times, CRC right
;        1 BUSLOW   the line was low before the trigger; nothing was sent
;        2 NORESP   no falling edge within 2401 ticks (400 us) of the release
;        3 SYNC     the synchronisation period was outside SMIN..SMAX ticks
;                   (defines: 756 and 1260 for 3 us +-25 %)
;        4 MISSING  a nibble's falling edge did not come within 801 ticks
;        5 RANGE    a nibble shorter than 11.5 or longer than 27.5 unit times
;        6 CRC      the CRC over status, data and CRC nibbles did not end at 0
; After the frame, or after an error, the firmware waits until the line has
; had no falling edge for 600 ticks (100 us; the sensor wants 90 us after the
; end pulse's falling edge) before it takes the next word.
;
; A nibble is the time between two falling edges, t ticks, against the
; synchronisation period S: value = round(56 t / S) - 12, by subtraction (no
; divide instruction). 56 t must fit 16 bits: t < 1024 ticks (170 us).
; r0 = arithmetic, r1 = time-outs and scratch, r2 = S, r3 = the last edge's
; tick count; OSR holds 11.5 S, LR the nibbles still to come, ISR the nibbles.
.program spc_master
.clkdiv 8
.shift_out right
.shift_in left
top:
    pull block
    out r0, 16                      ; L
    out r1, 16                      ; N
    mov lr, r1
    ldi r2, 0
    mov isr, null
    ldi r1, 1
    jmp !pin SPC, report            ; BUSLOW
    pin SPC, lo                     ; the trigger
low:
    jmp r0--, low
    pin SPC, hi                     ; released
    ldi r1, 2400
    wait fall SPC timeout r1        ; the sensor starts its synchronisation period
    mov r3, ticks
    ldi r1, 2
    jmp t, report                   ; NORESP
    ldi r1, 1500
    wait fall SPC timeout r1        ; and ends it: the first nibble starts
    mov r0, ticks
    ldi r1, 4
    jmp t, quiet                    ; MISSING
    mov r2, r0
    sub r2, r3                      ; S
    mov r3, r0
    ldi r1, 3
    cmp r2, SMIN
    jmp c, quiet                    ; SYNC
    cmp r2, SMAX + 1
    jmp !c, quiet
    mov r0, r2
    shl r0, 2
    mov r1, r0
    shl r0, 1
    add r0, r1                      ; 12 S
    mov r1, r2
    shr r1, 1
    sub r0, r1
    mov osr, r0                     ; 11.5 S
    ldi r0, 5
    mov crc, r0                     ; the seed
nibble:
    ldi r1, 800
    wait fall SPC timeout r1
    mov r1, ticks
    jmp t, missing
    mov r0, r1
    sub r0, r3                      ; t
    mov r3, r1
    mov r1, r0
    shl r0, 6
    shl r1, 3
    sub r0, r1                      ; 56 t
    mov r1, osr
    sub r0, r1                      ; 56 t - 11.5 S
    jmp c, range
    ldi r1, 15
div:
    sub r0, r2
    jmp c, got
    jmp r1--, div
range:
    ldi r1, 5
    jmp quiet                       ; RANGE
got:
    xor r1, 15                      ; the nibble
    mov r0, r1                      ; its bits, the highest first, into the ISR and the CRC
    shr r0, 3
    in r0, 1
    mov r0, r1
    shr r0, 2
    in r0, 1
    mov r0, r1
    shr r0, 1
    in r0, 1
    in r1, 1
    mov r1, lr
    sub r1, 1
    mov lr, r1
    jmp !z, nibble
    mov r0, crc
    ldi r1, 0
    jmp !r0, quiet
    ldi r1, 6                       ; CRC
    jmp quiet
missing:
    ldi r1, 4
quiet:                              ; r1 = the result. Wait for 100 us without a falling edge
    ldi r0, 599
    wait fall SPC timeout r0
    jmp !t, quiet
report:
    push block                      ; the nibbles
    in r1, 16
    in r2, 16
    push block
    jmp top
