; 600.0 Mbit/s Simultaneous Full-Duplex — 400 Mbit/s 8-bit Ethernet RX Capture Lane 0 (Core 0).
; Captures bytes 8m+0..3 into RXF0 (8-clock loop = 4-on / 4-off); with Core 1 captures a full
; 64-byte IEEE 802.3 Ethernet frame at 400.0 Mbit/s while Core 2 simultaneously transmits 200 Mbit/s!
; SYNC_BYPASS = 1<<16 (ui[0] = RX_DV is 1 clock fresher than uio[7:0]).
.program fd600_rx_cap0
.define RXD7 7
.define RX_DV 16
.define F_OVF 1                 ; F1 (F0 used by Core 2 TX launch!)
.clkdiv 1
.in_pins 0
.shift_in right autopush 32
armed:
    wait 0 pin RX_DV
    wait 1 pin RX_DV
    wait 1 pin RXD7             ; t=0: SFD 0xD5 -> t=1 is byte 0!
.wrap_target
    in pins, 8                  ; clk 0: byte 8m+0
    in pins, 8                  ; clk 1: byte 8m+1
    in pins, 8                  ; clk 2: byte 8m+2
    in pins, 8                  ; clk 3: byte 8m+3 -> 32-bit autopush to RXF0!
    nop                     [1] ; clk 4..5
    jmp rxf, overflow           ; clk 6: guard next autopush
    jmp !pin RX_DV, armed       ; clk 7: SYNC_BYPASS RX_DV is 0 right at byte 63!
.wrap
overflow:
    jmp !pin RX_DV, armed       ; clk 7: exact 64B capacity EOF is NOT an overflow!
    flag set F_OVF
    jmp armed
