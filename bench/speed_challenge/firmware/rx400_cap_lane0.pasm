; 400.0 Mbit/s 8-bit SDR Full-Byte Ethernet Capture — Lane 0 (Core 0, bytes 12m+0..3).
; Wire bus: RXD[7:0] -> uio[7:0] (2-flop), RX_DV -> ui[0] (SYNC_BYPASS = 1<<16, 1-flop).
; Captures 3 x 8 = 24 words = 96 bytes losslessly across Cores 0, 1, 2 at 400.0 Mbit/s!
.program rx400_cap_lane0
.define RXD7 7
.define RX_DV 16
.define F_OVF 0
.clkdiv 1
.in_pins 0
.shift_in right autopush 32
armed:
    wait 0 pin RX_DV
    wait 1 pin RX_DV
    wait 1 pin RXD7             ; t=0: SFD 0xD5 -> t=1 is byte 0!
.wrap_target
    in pins, 8                  ; clk 0: byte 12m+0
    in pins, 8                  ; clk 1: byte 12m+1
    in pins, 8                  ; clk 2: byte 12m+2
    in pins, 8                  ; clk 3: byte 12m+3 -> 32-bit autopush to RXF0!
    nop                     [5] ; clk 4..9
    jmp rxf, overflow           ; clk 10: guard next autopush
    jmp !pin RX_DV, armed       ; clk 11: SYNC_BYPASS RX_DV is 0 right at final byte!
.wrap
overflow:
    jmp !pin RX_DV, armed       ; clk 11: if frame just ended at exact 96B capacity, not an overflow!
    flag set F_OVF
    jmp armed
