; Bell 202 FSK modulator for HART as a square wave: 1200 Hz for a 1 (mark),
; 2200 Hz for a 0 (space), phase continuous. One core, 13 words. It turns the
; data line of hart_master (TXD) into the tone while RTS is high.
; This is the digital half of a modulator only. HART puts a filtered,
; slew-limited signal of about 1 mA peak to peak on the current loop: the
; shaping filter, the coupling and the loop driver are external analog parts,
; and a square wave straight from a pad is not a compliant HART signal.
; Read: TI application note SLAAEH0, 1.3 (1200 Hz = 1, 2200 Hz = 0, 1200
; bit/s, a nominal 1 mA peak-to-peak sinusoid); a secondary source.
;
; Pins (defines): TXD and RTS (inputs here: pads or virtual pins), FSK (an
; output pad owned by this core).
; How: a 16-bit phase accumulator is stepped once per 6-tick loop; each
; carry out of bit 15 is half a cycle and toggles the pin. CLKDIV 39 + 16/256
; (39.0625) at 48 MHz gives 204800 steps per second exactly, and the steps
; 768 and 1408 give 2400 and 4400 half cycles per second: 1200.000 and
; 2200.000 Hz on average. An edge falls on a step, so a single half cycle is
; up to one step (4.88 us: 1.2 % of a 1200 Hz half cycle, 2.1 % of a 2200 Hz
; one) from its ideal length. TXD is read every step: the tone changes within
; 4.88 us of a bit edge without a jump in phase, because the accumulator
; carries on. Without RTS the pin holds its last level: no extra edge when
; the carrier stops (the line is AC coupled).
; Limits: no amplitude or wave shape (digital), no carrier ramp. A finer step
; is possible (steps of 48 and 88 at CLKDIV 2 + 113/256 give 0.3 us); it was
; not built or tested.
.program hart_fsk_tx
    ldi r1, 768                       ; 1200 Hz
    ldi r2, 1408                      ; 2200 Hz
.wrap_target
off:
    wait 1 pin RTS                    ; no carrier: the pin keeps its level
loop:
    jmp !pin RTS, off
    jmp pin TXD, mark
    add r0, r2                        ; space
    jmp c, tog
    jmp loop                  [1]
mark:
    add r0, r1
    jmp c, tog
    jmp loop                  [1]
tog:
    pin FSK, toggle                   ; half a cycle
    jmp loop
.wrap
