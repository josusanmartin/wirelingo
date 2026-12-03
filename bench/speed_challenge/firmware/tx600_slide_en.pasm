; 600.0 Mbit/s 3-Core Striped 12-Bit Framed TX — Lane 2 + TX_EN (Core 2).
; Drives D[11:8] on uo[3:0] (P8..P11) and TX_EN on uo[4] (P12, free during QSPI write/idle!).
.program tx600_slide_en
.clkdiv 1
.out_pins 8 4
.side_pins 12
.side_set 1
.shift_out right autopull 32
.fifo join_tx
    nop                 side 0  ; align with Core 0/1 set pindirs
loop:
    wait 1 flag 0       side 0  ; host GO signal (F0)
    flag clr 0          side 0  ; clear F0 on cycle after all 3 cores pass wait!
    out r0, 32          side 0  ; autopull slide entry PC
    mov pc, r0          side 0  ; jump to (slide_end - frame_beats)
slide:
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
    out pins, 4         side 1
slide_end:
    jmp loop            side 0  ; TX_EN = 0 immediately after last 12-bit beat!
