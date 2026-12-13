; Optional 8N1 packed RX. Define RX and set IN_BASE to that pin, 8 ticks/bit.
; Same samples and little-endian packing as uart_rx_packed. Reserve R0, R1,
; R3, ISR, F0 (bad STOP) and F2 (one or more dropped groups). Clear shared
; flags and flush this core's FIFOs before enabling a fresh capture.
; After each fourth byte, decide at D+71. If RXF is full, including a pop
; on that tick, discard this whole group and increment R3 modulo 65536.
; Otherwise publish at D+72, before checking STOP. Never wait for the host.
; At rest 3-R1 bytes remain in the high end of ISR. No idle flush.
.program uart_rx_guarded
.shift_in right
    ldi r3, 0
    ldi r1, 3
    wait 1 pin RX
.wrap_target
start:
    wait 0 pin RX             [3]  ; D
    jmp pin RX, start              ; D+4  ignore false starts
    ldi r0, 7                 [6]
bitloop:
    in pins, 1                     ; D+12 + 8k. No autopush at the sample.
    jmp !r0, last
    jmp r0--, bitloop         [5]
last:
    jmp r1--, partial              ; D+70
    jmp rxf, drop                  ; D+71
    push block                     ; D+72  room guaranteed, only producer
    ldi r1, 3                 [1]
    jmp stop
drop:
    mov isr, null                  ; D+72
    add r3, 1
    flag set 2
    ldi r1, 3
stop:
    jmp pin RX, start              ; D+76 on all paths
    flag set 0
    wait 1 pin RX
.wrap
partial:
    jmp stop                  [4]  ; D+71..75
