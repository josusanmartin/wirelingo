; MII-50 4-bit SDR Ethernet RX exact byte-length counter (Core 1).
; Watches the exact same RXD3_OLD (uio[3]) and RX_DV (ui[0]) pads as Core 0
; (zero extra pins!). Counts exact byte length N for ANY even or odd frame
; length (64, 65, ..., 1517, 1518 bytes) and pushes N to RXF1 after EOF.
.program mii50_rx_len
.define RXD3_OLD 3              ; uio[3]: high on SFD nibble 0xD
.define RX_DV 16                ; ui[0]
.clkdiv 1
idle:
    wait 0 pin RX_DV
armed:
    ldi r0, 0
    wait 1 pin RX_DV
    wait 1 pin RXD3_OLD         ; completes on SFD 0xD -> next clock is byte 0!
count_loop:
    add r0, 1                   ; clk 0 of byte
    jmp pin RX_DV, count_loop   ; clk 1 of byte: RX_DV is 1 on valid byte's high nibble
    sub r0, 1                   ; subtract the 1 idle iteration that detected EOF
    mov isr, r0
    push noblock                ; 1 word per frame -> read lazily by host
    jmp armed
