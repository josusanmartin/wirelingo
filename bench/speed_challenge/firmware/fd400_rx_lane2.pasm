; 400.0 Mbit/s Simultaneous Full-Duplex — 200 Mbit/s 4-Bit Continuous RX Lane 2 (Core 2).
; Staggered +4 clocks from Core 1 after SFD: captures nibbles 8m+4..7 in an 8-clock loop.
.program fd400_rx_lane2
.define RXD3 3
.define RX_DV 16
.clkdiv 1
.in_pins 0
.shift_in left
armed:
    wait 0 pin RX_DV
    ldi r1, 0xCAFF              ; Lane 2 Fletcher sum1 seed
    ldi r2, 0xBABF              ; Lane 2 Fletcher sum2 seed
    wait 1 pin RX_DV
    wait 1 pin RXD3             ; t=0: SFD 0xD
    nop                     [3] ; t=1..4: stagger +4 clocks -> t=5 is nibble 4!
.wrap_target
    in pins, 4                  ; clk 0 (t=5, 13, ..., 8M-3)
    in pins, 4                  ; clk 1
    in pins, 4                  ; clk 2
    in pins, 4                  ; clk 3 (t=8, 16, ..., 8M)
    mov r0, isr                 ; clk 4 (t=9, ..., 8M+1)
    add r1, r0                  ; clk 5 (t=10, ..., 8M+2)
    add r2, r1                  ; clk 6 (t=11, ..., 8M+3)
    jmp !pin RX_DV, eof         ; clk 7 (t=12, ..., 8M+4): exits cleanly right after final word!
.wrap
eof:
    or r1, r2
    jmp !z, l2_bad
    flag set 2
l2_bad:
    flag set 6
    jmp armed
