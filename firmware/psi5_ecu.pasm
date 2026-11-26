; PSI5 receiver, ECU side (blind test round 2, docs/blind2/psi5.md): the
; digital side of a PSI5 transceiver. Sources are secondary (a decoder guide
; and transceiver datasheets; the PSI5 base standard is behind a form and was
; not read): docs/blind2/psi5.md lists what each figure rests on.
;
; The transceiver is external: a sync pulse generator on the sensor supply,
; triggered by SYNC, and a current comparator whose output is RX (high while
; the sensor draws its high current). What this program sees is that
; comparator's output: Manchester-coded frames at 125 kbit/s, idle low.
; A frame is two start bits "00", the data bits least significant first, and
; one even parity bit or three CRC bits (C2 first). A 0 is low then high (a
; rise in the middle of the bit), a 1 is high then low.
;
; Tick: 0.5 us (CLKDIV 24 at 48 MHz, exact); one bit is 16 ticks.
; Every period (PERIOD ticks, 1000 = 500 us) SYNC goes high for SYNCW ticks
; (62 = 31 us: only a trigger, the pulse's shape is the transceiver's). The
; period is kept by the tick counter, whatever the frames do, unless a frame
; is still running when it ends: that frame is finished first. RX is not
; watched from SYNC's rise until 3 us after its fall.
; Asynchronous mode (sensors sending unasked): SYNC on a virtual pin, SYNCW
; = 3 and PERIOD = 60000: then RX is unwatched for 5.5 us once every 30 ms,
; and a frame whose first rise falls there is lost or misread.
; Decoder: the first rise of RX is the middle of start bit 1. From each
; mid-bit transition the next bit's first half is sampled 11 ticks later
; (5.5 us: 3/4 of a bit less half a tick) and the next mid-bit transition is
; waited for until 21 ticks (10.5 us) after the last one, so every bit
; re-synchronises the decoder: a sensor's bit time may be anywhere in the
; +/- 5 % a PSI5 sensor is allowed, and well beyond (the tests measure it).
;
; Checking. The CRC tap takes every bit after the start bits. The host
; configures it and the defines: parity: CRCCTRL = 0x100001 (width 1, POLY
; 1, IN_TAP), CRCINIT = 0; 3-bit CRC x^3 + x + 1: CRCCTRL = 0x120003 (width
; 3, POLY 011, IN_TAP), CRCINIT = 2. In both cases a good frame leaves 0.
; NB = the bits after the start bits (data + 1, or data + 3; 2..31).
;
; Host protocol: nothing is pushed by the host. RX FIFO, two words per
; frame (pushed without blocking: if the host is too slow words are lost and
; it sees two words of one kind in a row):
;   data word, [31] = 0: the NB bits, first received in bit 0 (so the data
;       value is [n-1:0], and the parity bit or C2, C1, C0 sit above it)
;   info word, [31] = 1: [15:0] the timeout register when the frame's first
;       rise was seen: PERIOD - 2 - this ticks after SYNC was set (the pads
;       and the synchroniser add 0 to 1 tick: the rise itself was 0.25 us
;       +/- 0.25 us earlier), and the frame began half a bit before it;
;       [16] parity or CRC wrong, [17] a mid-bit transition missing (frame
;       too short, or not Manchester), [18] start bit 2 was not a 0, [19]
;       the line was high again within 9 us of the last bit's transition
;       (a frame longer than NB bits)
; With [17] or [18] the data word is not valid.
;
; Defines: SYNC, RX (pins), NB, CRCINIT, PERIOD (ticks, 1000), SYNCW (ticks, 62).
; r0 = scratch, r1 = bits left, r2 = flags, r3 = ticks left in the period.
; The OSR keeps the tick count at which the period began.
.program psi5_ecu
.clkdiv 24
.shift_in right
.in_pins RX
.define F_CHECK 1
.define F_VIOL 2
.define F_START 4
.define F_LONG 8
period:
    pin SYNC, hi                      ; the sync pulse's trigger
    mov r0, ticks
    mov osr, r0               [SYNCW - 3]
    pin SYNC, lo
next:
    mov r0, ticks
    mov r3, osr
    sub r0, r3                        ; ticks since the period began
    ldi r3, PERIOD - 9
    sub r3, r0                        ; ticks left
    jmp c, period                     ; none: a frame ran over the period's end
    wait rise RX timeout r3           ; the middle of start bit 1
    jmp t, period
    ldi r0, CRCINIT
    mov crc, r0
    ldi r2, 0x8000                    ; flags; bit 15 marks the info word
    ldi r1, NB - 1            [5]
    jmp pin RX, bad_start             ; start bit 2: its first half is low
    ldi r0, 8
    wait rise RX timeout r0           ; and it rises in the middle
    jmp t, bad_start
    nop
bit:
    nop                       [7]
    in pins, 1                        ; the first half of the bit is its value
    ldi r0, 8
    wait edge RX timeout r0           ; the mid-bit transition
    jmp t, viol
    jmp r1--, bit
    mov r0, crc
    jmp !r0, good
    or r2, F_CHECK
good:
    in null, 32 - NB                  ; right-align the bits
    push noblock                      ; the data word
    in r3, 16
    ldi r0, 7                 [2]
    wait 1 pin RX timeout r0          ; 5.5 to 9 us after the last transition: no further bit
    jmp t, info
    or r2, F_LONG
    jmp quiet
bad_start:
    or r2, F_START
    jmp broken
viol:
    or r2, F_VIOL
broken:
    in null, 32 - NB
    push noblock                      ; the data word (not valid)
    in r3, 16
quiet:                                ; let the line be still for 12 us (60 tries at most)
    ldi r1, 60
quiet1:
    ldi r0, 24
    wait edge RX timeout r0
    jmp t, info
    jmp r1--, quiet1
info:
    in r2, 16
    push noblock                      ; the info word
    jmp next
