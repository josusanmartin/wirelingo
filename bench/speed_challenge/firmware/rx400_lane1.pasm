; 400.0 Mbit/s Continuous 8-bit SDR Framed RX + 96-bit HW Fletcher-32x3 Verifier (Core 1 / Lane 1).
; Staggered +2 clocks from Core 0 after SFD: captures bytes 6m+2, 6m+3 in a 6-clock
; zero-bubble loop. Sets F1 on zero-residue Fletcher-32 pass, then F5 (done) for Core 0.
.program rx400_lane1
.define RXD7 7
.define RX_DV 16
.clkdiv 1
.in_pins 0
.shift_in left
armed:
    wait 0 pin RX_DV
    ldi r1, 0xCAFF              ; lane 1 Fletcher sum1 seed (0xCAFE ^ 1)
    ldi r2, 0xBABF              ; lane 1 Fletcher sum2 seed (0xBABE + 1)
    wait 1 pin RX_DV
    wait 1 pin RXD7             ; t=0: SFD 0xD5
    nop                     [1] ; t=1..2: stagger +2 clocks -> t=3 is byte 2!
.wrap_target
    in pins, 8                  ; clk 0 (t=3, 9, ...): byte 6m+2
    in pins, 8                  ; clk 1 (t=4, 10, ...): byte 6m+3
    jmp !pin RX_DV, eof         ; clk 2 (t=5, 11, ...): exits on idle BEFORE modifying (r1,r2)
    mov r0, isr                 ; clk 3
    add r1, r0                  ; clk 4: Fletcher sum1 += word
    add r2, r1                  ; clk 5: Fletcher sum2 += sum1 -> 0-clk wrap!
.wrap
eof:
    or r1, r2
    jmp !z, lane1_bad
    flag set 1                  ; Lane 1 zero-residue passed!
lane1_bad:
    flag set 5                  ; notify Core 0: Lane 1 complete
    jmp armed
