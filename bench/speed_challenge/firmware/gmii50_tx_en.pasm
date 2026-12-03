; 400.0 Mbit/s 8-bit SDR Framed Ethernet TX — TX_EN Lockstep Controller (Core 2).
; Drives TX_EN on uo[0] (P8) via side-set in exact clock alignment with Core 0 (uio[3:0])
; and Core 1 (uio[7:4]) computed-jump unrolled slides.
; Host queues frame_bytes - 1 into TXF2 after pre-staging TXF0 and TXF1, then pulses F1
; (host A_FSET = 2) to trigger a frame launch. Core 2 releases F0 to Cores 0 & 1 simultaneously!
.program gmii50_tx_en
.clkdiv 1
.side_pins 8                    ; uo[0] = TX_EN
.side_set 1
.fifo join_tx
.wrap_target
    wait 1 flag 1 clear         side 0  ; host GO signal (TXF0/TXF1 pre-staged!)
    pull block                  side 0  ; pull frame_bytes - 1
    mov r0, osr                 side 0
    flag set 0                  side 0  ; t=0: release Core 0 & Core 1 simultaneously
    flag clr 0                  side 0  ; t=1: Core 0/1 complete wait 1 flag 0
    nop                         side 0  ; t=2: Core 0/1 execute out r0, 32 (entry PC)
    nop                         side 0  ; t=3: Core 0/1 execute mov pc, r0 (jump into slide)
    wait 1 pin 15 timeout r0    side 1  ; t=4..4+L-1: TX_EN = 1 for EXACTLY L clocks!
.wrap
