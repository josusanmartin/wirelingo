; 400.0 Mbit/s Continuous 8-bit SDR Framed RX + 96-bit HW Fletcher-32x3 + 140 ns Cut-Through Match (Core 2 / Lane 2).
; During t=1..4 (before Lane 2's first bytes 4..5 arrive at t=5!), Core 2 inspects bytes 0..1
; (16-bit Metric) against host-loaded threshold in r3 and asserts MATCH_HIT (uo[2]) via side-set
; at t=9 (7 clocks = 140 ns after Metric arrived!) while simultaneously computing Lane 2's
; Fletcher-32 over bytes 6m+4, 6m+5 with zero dropped bytes!
.program rx400_lane2
.define RXD7 7
.define RX_DV 16
.clkdiv 1
.in_pins 0
.side_pins 10                   ; uo[2] = MATCH_HIT
.side_set 1 opt
.shift_in left
    pull block          side 0  ; load 16-bit cut-through threshold into r3
    mov r3, osr
armed:
    wait 0 pin RX_DV
    ldi r1, 0xCAFC              ; lane 2 Fletcher sum1 seed (0xCAFE ^ 2)
    ldi r2, 0xBAC0              ; lane 2 Fletcher sum2 seed (0xBABE + 2)
    wait 1 pin RX_DV
    nop                 side 0  ; clear MATCH_HIT at start of new frame
    wait 1 pin RXD7             ; t=0: SFD 0xD5
    ; t=1..4: cut-through inspect bytes 0..1 (16-bit big-endian Metric)
    in pins, 8                  ; t=1: byte 0 (Metric_hi)
    in pins, 8                  ; t=2: byte 1 (Metric_lo)
    mov r0, isr                 ; t=3: r0 = Metric
    cmp r0, r3                  ; t=4: C = (Metric < threshold)
    ; t=5..10: capture Lane 2 word 0 (bytes 4..5) while applying cut-through verdict
    in pins, 8                  ; t=5: byte 4
    in pins, 8                  ; t=6: byte 5
    mov r0, isr                 ; t=7: r0 = bytes 4..5 (C preserved!)
    jmp c, nohit                ; t=8: branch if Metric < threshold
    add r1, r0          side 1  ; t=9: MATCH_HIT rises! (140 ns after Metric!)
    add r2, r1                  ; t=10 -> falls straight into loop at t=11 (byte 10)!
.wrap_target
loop:
    in pins, 8                  ; clk 0 (t=11, 17, ..., 6M-1): byte 6m+4
    in pins, 8                  ; clk 1 (t=12, 18, ..., 6M):   byte 6m+5
    mov r0, isr                 ; clk 2 (t=13, 19, ..., 6M+1)
    add r1, r0                  ; clk 3 (t=14, 20, ..., 6M+2)
    add r2, r1                  ; clk 4 (t=15, 21, ..., 6M+3)
    jmp !pin RX_DV, eof         ; clk 5 (t=16, 22, ..., 6M+4): exits cleanly after final word!
.wrap
nohit:
    add r1, r0          side 0  ; t=9: MATCH_HIT stays 0
    add r2, r1                  ; t=10
    in pins, 8                  ; t=11: byte 10
    in pins, 8                  ; t=12: byte 11
    mov r0, isr                 ; t=13
    add r1, r0                  ; t=14
    add r2, r1                  ; t=15
    jmp pin RX_DV, loop         ; t=16: jumps right to loop at t=17 (byte 16)!
eof:
    or r1, r2
    jmp !z, lane2_bad
    flag set 2                  ; Lane 2 zero-residue passed!
lane2_bad:
    flag set 6                  ; notify Core 0: Lane 2 complete
    jmp armed
