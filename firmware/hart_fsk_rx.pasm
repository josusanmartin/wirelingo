; Bell 202 FSK demodulator for HART by zero-crossing timing: the time between
; two edges of a comparator's output says which tone is on the line. One
; core, 24 words. It gives hart_master its RXD and CD.
; This is the digital half of a demodulator only: the band-pass filter (TI
; SLAAEH0 1.3: typically 500 Hz to 10 kHz) and the comparator with hysteresis
; in front of it are external analog parts, and what was tested is an ideal
; two-level input with no noise. A HART modem IC does this job better.
;
; Pins: FSKIN = IN_BASE (an input pad: the comparator), RXDO and CDO
; (defines; output pins owned by this core, virtual or pads).
; Tick: 0.814 us (CLKDIV 39 + 16/256 at 48 MHz, the modulator's).
; How: a half cycle is 416.7 us at 1200 Hz and 227.3 us at 2200 Hz. After
; each edge the core waits for the next one for THR ticks (about 280 us from
; the edge). An edge in time: a 2200 Hz half cycle, RXDO low. No edge in
; time: RXDO high (1200 Hz), and the edge must still come before about 480 us,
; else the carrier is gone: CDO low, RXDO high. A half cycle shorter than
; about 180 us is not a HART tone and also drops CDO. CDO rises after NCD
; half cycles in band (6: 2.5 ms of 1200 Hz), and until then RXDO stays high:
; the first interval after a carrier starts is a part of a half cycle and
; would read as 2200 Hz.
; The edge is watched with `wait pins != r3`, a level compare against the
; last level seen, so an edge that falls between two waits is not lost.
;
; What it costs: the tone is known only when a half cycle ends or runs past
; THR, so RXDO follows a bit edge on the line late, by about 120 to 400 us
; depending on where in a half cycle the bit edge fell (arithmetic in
; docs/blind2/hart.md; 125 to 406 us measured in the model tests). That is
; 280 us of spread, a third of a bit: a UART sampling at mid-bit still reads
; right with about 0.17 bit to spare before the sender's clock error is
; counted. A filter or
; an edge-position estimate would do better; neither is built.
.program hart_fsk_rx
.in_pins FSKIN
.define THR 337                       ; 280 us less the 8 ticks between two waits
.define KMIN 213                      ; 180 us, counted the same way
.define TMAX2 244                     ; the rest of 480 us
.define NCD 6
    mov r3, pins                      ; the level now
lost:
    pin CDO, lo
    pin RXDO, hi                      ; idle: mark
    ldi r1, NCD                       ; half cycles to see before the carrier counts
    wait pins != r3 mask 1            ; any edge
    xor r3, 1
.wrap_target
top:
    ldi r0, THR
    wait pins != r3 mask 1 timeout r0
    jmp t, long
    xor r3, 1                         ; an edge in time
    cmp r0, THR - KMIN + 1
    jmp !c, lost                      ; too soon: not a HART tone
    jmp r1, acq                       ; no carrier detect yet: RXDO stays high
    pin RXDO, lo                      ; 2200 Hz: space
    jmp top
long:
    pin RXDO, hi                      ; 1200 Hz, if its edge comes
    ldi r0, TMAX2
    wait pins != r3 mask 1 timeout r0
    jmp t, lost                       ; no carrier
    xor r3, 1
    jmp !r1, top
acq:
    sub r1, 1
    jmp !z, top
    pin CDO, hi                       ; enough half cycles in band
.wrap
