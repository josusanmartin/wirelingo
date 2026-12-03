; MII-50 4-bit SDR Ethernet RX — 200.0 Mbit/s sustained host-coupled (Core 0).
; Dual-age SYNC_BYPASS capture:
;   RXD[3:0] -> uio[3:0] (2-flop sync, older/low nibble of byte)
;   RXD[3:0] -> uio[7:4] (SYNC_BYPASS = 0xF0, 1-flop sync, newer/high nibble)
;   RX_DV    -> ui[0] (P16, 2-flop sync, same age as uio[3:0])
;   RX_IRQ   -> uo[0] (P8, active while frame is in progress)
;
; One `in pins, 8` captures an entire unscrambled byte {high_nib, low_nib} in 1
; clock, leaving every odd clock free for EOF detection and RXF overflow check!
; 4 bytes every 8 clocks = 1 word / 8 clocks = 200.0 Mbit/s matching QSPI READ_FIXED.
; Pushes START_MARKER (0xA55A0001) during preamble, then raw 32-bit packed bytes,
; then TRAILER (0xBEEF0000 | flags) on EOF, then drops IRQ (uo[0]) low.
; Host frames unambiguously via out-of-band IRQ + Core 1 exact length (RXF1), so
; arbitrary 0xBEEFxxxx / 0xA55A0001 / 0x00000000 payload words never collide.
; Never drops silently: sets F_OVF (F0).
.program mii50_rx_data
.define RXD3_OLD 3              ; uio[3]: high on SFD high nibble 0xD (0x5 has bit3=0)
.define RX_DV 16                ; ui[0]
.define IRQ 8                   ; uo[0]
.define F_OVF 0
.clkdiv 1
.in_pins 0
.side_set 1
.side_pins 8
.shift_in right autopush 32
idle:
    wait 0 pin RX_DV side 0
armed:
    ldi r3, 0 side 0            ; flags: bit1 = overflow
    wait 1 pin RX_DV side 0
    ; Preamble gives >= 14 clocks before SFD: push START_MARKER before SFD
    jmp rxf, overflow side 0
    ldi r0, 0x0001 side 0
    in r0, 16 side 0
    ldi r0, 0xA55A side 0
    in r0, 16 side 0            ; autopush 0xA55A0001
    wait 1 pin RXD3_OLD side 0  ; completes on SFD 0xD -> next clock is byte 0!
.wrap_target
s0: in pins, 8 side 1           ; clk 0: byte 0 (raises IRQ on exact byte 0!)
    jmp !pin RX_DV, end0 side 1 ; clk 1: N % 4 == 0 (0 valid bytes in ISR)
s1: in pins, 8 side 1           ; clk 2: byte 1
    jmp !pin RX_DV, end1 side 1 ; clk 3: N % 4 == 1 (1 valid byte in ISR)
s2: in pins, 8 side 1           ; clk 4: byte 2
    jmp rxf, overflow side 1    ; clk 5: guard s3 autopush (never silently stall!)
s3: in pins, 8 side 1           ; clk 6: byte 3 -> 32-bit autopush!
    jmp !pin RX_DV, end23 side 1 ; clk 7: N % 4 == 2 or 3 (last word already pushed!)
.wrap

overflow:
    or r3, 2 side 1
    flag set F_OVF side 1
    mov isr, null side 1
    wait 0 pin RX_DV side 1
    jmp tail side 1

end0:
    mov isr, null side 1        ; discard the 1 idle byte shifted by s0
    jmp tail side 1

end1:
    ; ISR holds {idle_b1, b0} in bits [31:16]; shift 16 zeros so b0 sits at [7:0]
    jmp rxf, overflow side 1
    in null, 16 side 1 [3]      ; autopush {0, 0, idle, b0}; balance IRQ pulse width
    jmp tail side 1
end23:
    nop side 1 [1]              ; balance IRQ pulse width to 8*nw + 8
tail:
    ; Wait for RXF room before pushing trailer, then drop IRQ (T_irq_hi = 8*nw + {7,8,9})
    wait 0 pin RX_DV side 1
    jmp rxf, tail side 1
    in r3, 16 side 1
    ldi r0, 0xBEEF side 1
    in r0, 16 side 1            ; autopush trailer 0xBEEF0000 | flags
    jmp armed side 0
