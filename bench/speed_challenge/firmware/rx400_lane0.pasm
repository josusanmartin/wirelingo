; 400.0 Mbit/s Continuous 8-bit SDR Framed RX + 96-bit HW Fletcher-32x3 Verifier (Core 0 / Lane 0).
; Wire bus (100% QSPI-coexistent):
;   RXD[7:0] -> uio[7:0] (8 bits/clock @ 50 MHz = 400.0 Mbit/s, NO SYNC_BYPASS needed!)
;   RX_DV    -> ui[0] (P16)
;   FRAME_OK -> uo[0] (P8, owned by Core 0)
;   FRAME_ERR-> uo[1] (P9, owned by Core 0)
;   MATCH_HIT-> uo[2] (P10, owned by Core 2 — rises in 140 ns / 7 clocks after Metric!)
;
; Captures bytes 6m+0, 6m+1 in a 6-clock zero-bubble hardware-wrapped loop, computing
; Fletcher-32 mod 65536 (s1 += word; s2 += s1) over 100% of Lane 0 bytes forever.
; At EOF, gathers Lane 1 (F1/F5) and Lane 2 (F2/F6) verdicts, drives FRAME_OK/FRAME_ERR,
; and logs {frame_seq[15:0], status[15:0]} to RXF0.
.program rx400_lane0
.define RXD7 7
.define RX_DV 16
.define OK_PIN 8
.define ERR_PIN 9
.clkdiv 1
.in_pins 0
.shift_in left
    ldi r3, 0                   ; verified frame sequence counter
armed:
    wait 0 pin RX_DV
    ldi r1, 0xCAFE              ; non-zero lane 0 Fletcher sum1 seed
    ldi r2, 0xBABE              ; non-zero lane 0 Fletcher sum2 seed
    wait 1 pin RX_DV
    pin OK_PIN, lo
    pin ERR_PIN, lo
    flag clr 0
    flag clr 1
    flag clr 2
    wait 1 pin RXD7             ; t=0: SFD 0xD5 -> t=1 is byte 0!
.wrap_target
    in pins, 8                  ; clk 0 (t=1, 7, ...): byte 6m+0
    in pins, 8                  ; clk 1 (t=2, 8, ...): byte 6m+1
    jmp !pin RX_DV, eof         ; clk 2 (t=3, 9, ...): exits on idle BEFORE modifying (r1,r2)
    mov r0, isr                 ; clk 3: 16-bit big-endian word
    add r1, r0                  ; clk 4: Fletcher sum1 += word (mod 65536)
    add r2, r1                  ; clk 5: Fletcher sum2 += sum1 (mod 65536) -> 0-clk wrap!
.wrap
eof:
    or r1, r2
    jmp !z, lane0_bad
    flag set 0                  ; Lane 0 zero-residue passed!
lane0_bad:
    wait 1 flag 5 clear         ; wait for Core 1 EOF handshake
    wait 1 flag 6 clear         ; wait for Core 2 EOF handshake
    add r3, 1
    mov r0, flags
    and r0, 7                   ; all 3 lane-OK flags (F0, F1, F2)
    cmp r0, 7
    jmp !z, frame_bad
    pin OK_PIN, hi
    mov isr, r3
    ldi r1, 1                   ; status = 0x0001 (ALL 96 BITS OK)
    in r1, 16                   ; ISR = {frame_seq[15:0], 0x0001}
    push noblock
    jmp armed
frame_bad:
    pin ERR_PIN, hi
    mov isr, r3
    ldi r1, 0xE000
    or r0, r1                   ; status = 0xE000 | lane_ok_mask
    in r0, 16                   ; ISR = {frame_seq[15:0], 0xE000 | mask}
    push noblock
    jmp armed
