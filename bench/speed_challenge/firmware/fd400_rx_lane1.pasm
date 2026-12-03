; 400.0 Mbit/s Simultaneous Full-Duplex — 200 Mbit/s 4-Bit Continuous RX Lane 1 (Core 1).
; Wire bus: RXD[3:0] -> uio[3:0] (ZERO extra SYNC_BYPASS pads!), RX_DV -> ui[0] (P16).
; Drives RX_OK on uo[1] (P9) and RX_ERR on uo[2] (P10).
; Captures 4 nibbles (2 bytes = 16-bit word) every 8 clocks -> 64-bit HW Fletcher-32x2
; together with Core 2 while Core 0 simultaneously transmits 200 Mbit/s on uio[7:4]+uo[0]!
.program fd400_rx_lane1
.define RXD3 3                  ; uio[3]: high on SFD high nibble 0xD
.define RX_DV 16                ; ui[0]
.define OK_PIN 9                ; uo[1]
.define ERR_PIN 10              ; uo[2]
.clkdiv 1
.in_pins 0
.shift_in left
    ldi r3, 0                   ; frame counter
armed:
    wait 0 pin RX_DV
    ldi r1, 0xCAFE              ; Lane 1 Fletcher sum1 seed
    ldi r2, 0xBABE              ; Lane 1 Fletcher sum2 seed
    wait 1 pin RX_DV
    pin OK_PIN, lo
    pin ERR_PIN, lo
    flag clr 1
    flag clr 2
    wait 1 pin RXD3             ; t=0: SFD 0xD -> t=1 is nibble 0!
.wrap_target
    in pins, 4                  ; clk 0 (t=1, 9, ...): nib 0
    in pins, 4                  ; clk 1: nib 1
    in pins, 4                  ; clk 2: nib 2
    in pins, 4                  ; clk 3: nib 3 -> ISR[15:0] = 16-bit word!
    jmp !pin RX_DV, eof         ; clk 4: exits on idle BEFORE modifying (r1, r2)
    mov r0, isr                 ; clk 5
    add r1, r0                  ; clk 6: Fletcher sum1 += word
    add r2, r1                  ; clk 7: Fletcher sum2 += sum1 -> 0-clk wrap!
.wrap
eof:
    or r1, r2
    jmp !z, l1_bad
    flag set 1
l1_bad:
    wait 1 flag 6 clear         ; wait for Core 2 EOF handshake
    add r3, 1
    mov r0, flags
    and r0, 6                   ; F1 & F2
    cmp r0, 6
    jmp !z, f_err
    pin OK_PIN, hi
    mov isr, r3
    ldi r1, 1
    in r1, 16
    push noblock
    jmp armed
f_err:
    pin ERR_PIN, hi
    mov isr, r3
    ldi r1, 0xE000
    or r0, r1
    in r0, 16
    push noblock
    jmp armed
