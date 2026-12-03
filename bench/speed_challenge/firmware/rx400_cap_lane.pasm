; 400.0 Mbit/s 8-bit SDR Full-Byte Ethernet Capture — Staggered Lane (Core 1: STAGGER_M1=3, Core 2: STAGGER_M1=7).
.program rx400_cap_lane
.define RXD7 7
.define RX_DV 16
.define F_OVF 0
.define STAGGER_M1 3
.clkdiv 1
.in_pins 0
.shift_in right autopush 32
armed:
    wait 0 pin RX_DV
    wait 1 pin RX_DV
    wait 1 pin RXD7             ; t=0: SFD 0xD5
    nop            [STAGGER_M1] ; 4 clks (Core 1 -> t=5) or 8 clks (Core 2 -> t=9)
.wrap_target
    in pins, 8                  ; clk 0
    in pins, 8                  ; clk 1
    in pins, 8                  ; clk 2
    in pins, 8                  ; clk 3 -> 32-bit autopush!
    nop                     [5] ; clk 4..9
    jmp rxf, overflow           ; clk 10
    jmp !pin RX_DV, armed       ; clk 11
.wrap
overflow:
    jmp !pin RX_DV, armed       ; clk 11: if frame just ended at exact 96B capacity, not an overflow!
    flag set F_OVF
    jmp armed
