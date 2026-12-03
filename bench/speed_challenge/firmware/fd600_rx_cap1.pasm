; 600.0 Mbit/s Simultaneous Full-Duplex — 400 Mbit/s 8-bit Ethernet RX Capture Lane 1 (Core 1).
; Staggered +4 clocks from Core 0 after SFD: captures bytes 8m+4..7 into RXF1.
.program fd600_rx_cap1
.define RXD7 7
.define RX_DV 16
.define F_OVF 1
.clkdiv 1
.in_pins 0
.shift_in right autopush 32
armed:
    wait 0 pin RX_DV
    wait 1 pin RX_DV
    wait 1 pin RXD7             ; t=0: SFD 0xD5
    nop                     [3] ; t=1..4: stagger +4 clocks -> t=5 is byte 4!
.wrap_target
    in pins, 8                  ; clk 0: byte 8m+4
    in pins, 8                  ; clk 1: byte 8m+5
    in pins, 8                  ; clk 2: byte 8m+6
    in pins, 8                  ; clk 3: byte 8m+7 -> 32-bit autopush to RXF1!
    nop                     [1] ; clk 4..5
    jmp rxf, overflow           ; clk 6
    jmp !pin RX_DV, armed       ; clk 7
.wrap
overflow:
    jmp !pin RX_DV, armed       ; clk 7: exact 64B capacity EOF is NOT an overflow!
    flag set F_OVF
    jmp armed
