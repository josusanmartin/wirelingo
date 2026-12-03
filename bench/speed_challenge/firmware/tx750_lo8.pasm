; 750 Mbit/s (15-bit TX) & 1.000 Gbit/s (20-pin FD) — Core 0 uio[7:0] (400 Mbit/s @ 50 MHz).
; Uses all 16 words of FJOIN_TX = 64 consecutive 8-bit beats with zero bubbles, then idles 0x00.
.program tx750_lo8
.clkdiv 1
.out_pins 0 8
.shift_out right autopull 32
.fifo join_tx
    mov pindirs, ~null          ; drive all 8 uio[7:0] pins as outputs
    mov pins, null              ; idle = 0x00
loop:
    wait 1 flag 0               ; exact lockstep start with Core 1 (and Core 2 in 1G FD)
    nop                         ; align with Core 1 flag clr 0
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    out pins, 8
    mov pins, null              ; clean in-band idle = 0x00 immediately after beat 63
    jmp loop
