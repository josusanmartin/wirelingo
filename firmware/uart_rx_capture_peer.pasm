; Optional peer for autonomous usb_enum: core1/bank1, F6, read-only RX16.
; USB retains core0/F0..F5/line unit/pads0..1; not FIFO-USB compatible.
; Declared-length UART capture, core1, 8N1/LSB-first, one logical RX define.
; CLKDIV=f_clk/(8*baud), IN_BASE=RX; host pays R1=N (1..32), R2=N mod4.
; Empty target FIFOs and stopped/disabled target required before arming.
; Full groups autopush little endian. Final1..3 bytes PUSH high aligned.
; HALT follows final STOP sample (not necessarily physical STOP end).
; Bad STOP sets sticky F6, retaining suspect data. F6 belongs to this workload.
; Earlier full words may appear before STOP validation; wait for HALT/status/F6.
; Known length/start required: no idle packet inference or timeout/flush promise.
; START is read again at D4, its middle, as uart_rx does: a low pulse that is
; over by then is not counted as a frame (docs/fault-testing.md, finding 1).
.program uart_rx_capture_peer
.shift_in right autopush 32
    wait 1 pin RX
.wrap_target
start:
    wait 0 pin RX              [3]  ; D, D1..3
    jmp pin RX, start               ; D4, mid START: high again is a glitch, no frame, R1 kept
    ldi r0, 7                  [6]  ; D5..11
bitloop:
    in pins, 1                      ; D12+8k
    jmp !r0, last
    jmp r0--, bitloop          [5]  ; r0 is not 0 here: always taken, next sample 8 ticks on
last:
    sub r1, 1                       ; D70, counts offered frames, bad bytes retained
    jmp !r1, final_stop              ; D71
    nop                        [3]  ; D72..75
    jmp pin RX, start               ; D76, ordinary rearm remains D77
    flag set 6
    wait 1 pin RX
.wrap
final_stop:
    nop                        [3]  ; D72..75
    jmp pin RX, finish              ; D76
    flag set 6
finish:
    jmp !r2, halted                 ; complete groups already autopushed
    push block                     ; partial groups only, no metadata word
halted:
    halt
