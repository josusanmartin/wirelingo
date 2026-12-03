; 750 Mbit/s (15-bit TX) & 1.000 Gbit/s (20-pin FD) — Core 1 uo[6:0] (350 Mbit/s @ 50 MHz).
; 16 words x 28 bits (4 beats of 7 bits/word) = 64 consecutive 7-bit beats, then idles 0x00.
.program tx750_hi7
.clkdiv 1
.out_pins 8 7
.shift_out right autopull 28
.fifo join_tx
    nop                         ; align with Core 0 mov pindirs
    mov pins, null              ; idle = 0x00 on uo[6:0]
loop:
    wait 1 flag 0               ; exact lockstep start with Core 0
    flag clr 0                  ; clear F0 on cycle after all cores pass wait
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    out pins, 7
    mov pins, null              ; clean in-band idle = 0x00 immediately after beat 63
    jmp loop
