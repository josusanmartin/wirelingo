; MII-50 4-bit SDR Ethernet TX_EN framing controller (Core 1).
; Drives TX_EN on uo[0] (P8) via side-set in exact cycle lockstep with Core 0.
; Host queues descriptor words in TXF1:
;   word 0: frame0_nibbles - 1
;   word 1: gap0_nibbles - 5     (wait 1 pin 15 timeout r0 + 4 pull/mov clocks)
;   word 2: frame1_nibbles - 1
;   ...
; Stalls cleanly with TX_EN = 0 when descriptor FIFO empties after last frame.
.program mii50_tx_ctrl
.clkdiv 1
.side_pins 8
.side_set 1
.fifo join_tx
    pull block                  side 0
    mov r0, osr                 side 0
    flag set 0                  side 0  ; release Core 0 at t+1
    nop                         side 0  ; align with Core 0's wait completion
.wrap_target
    wait 1 pin 15 timeout r0    side 1  ; TX_EN = 1 for exactly r0 + 1 clocks
    pull block                  side 0  ; TX_EN = 0; stalls cleanly after final frame
    mov r0, osr                 side 0
    wait 1 pin 15 timeout r0    side 0  ; inter-frame gap
    pull block                  side 0  ; next frame_nibbles - 1
    mov r0, osr                 side 0
.wrap
