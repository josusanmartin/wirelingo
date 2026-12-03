; MII-50 4-bit SDR Ethernet TX data lane — 200.0 Mbit/s @ 50 MHz (Core 0).
; Drives TXD[3:0] on uio[3:0] at 4 bits/clock (1 32-bit word per 8 clocks),
; saturating the QSPI hostport's exact 200 Mbit/s physical ceiling.
; Synchronised cycle-for-cycle to Core 1's TX_EN (uo[0]) via global flag F0.
.program mii50_tx_data
.clkdiv 1
.out_pins 0 4
.set_pins 0 4
.shift_out right autopull 32
.fifo join_tx
    set pindirs, 15             ; uio[3:0] outputs
    wait 1 flag 0               ; exact lockstep start with Core 1 TX_EN
.wrap_target
    out pins, 4                 ; 1 nibble/clk = 200.0 Mbit/s, 0 bubbles
.wrap
