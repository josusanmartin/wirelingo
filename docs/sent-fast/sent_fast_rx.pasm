; SENT fast-channel receiver demonstration, six data nibbles, continuous frames.
; RX is a logical input pad, e.g. 16 (ui[0]). Project clock 48 MHz, CLKDIV 4.
; Receiver tick = 1/12 us; nominal SENT unit = 4 us. The 56-unit sync is
; measured on each frame. Registers hold a previous timestamp, the measured
; unit and arithmetic scratch. The ISR packs status then the six data nibbles.
; CRCCTRL: width 4, polynomial 0xD, OUT_TAP enabled, IN_TAP disabled.
; F0 is sticky on bad width, bad CRC or timeout; successful frames use one RX
; word, bits [27:24] status, [23:0] data in transmission order.
.program sent_fast_rx
.shift_in left
.shift_out left
.define ERROR 0
.define SYNC_MIN 2140
.define SYNC_MAX 3240
.define GAP_TIMEOUT 12000

idle:
    wait fall RX
    mov r3, ticks
sync_measure:
    ldi r1, GAP_TIMEOUT
    wait fall RX timeout r1
    jmp t, missing_edge
    mov r1, ticks
    mov r0, r1
    sub r0, r3
    mov r3, r1
    cmpw r0, SYNC_MIN
    jmp c, sync_measure
    cmpw r0, SYNC_MAX + 1
    jmp !c, sync_measure

    ; Divide the sync length by 56 with rounding.
    add r0, 28
    ldi r2, 0
sync_divide:
    cmp r0, 56
    jmp c, frame
    sub r0, 56
    add r2, 1
    jmp sync_divide

frame:
    mov isr, null
    ; Seed 5 advanced by four zero bits. This is the initial value for
    ; the tap's feedback convention and the recommended padded SENT CRC.
    ldi r0, 3
    mov crc, r0
    call read_nibble
    in r0, 4                 ; status is excluded from the CRC
    call read_nibble
    call data_nibble
    call read_nibble
    call data_nibble
    call read_nibble
    call data_nibble
    call read_nibble
    call data_nibble
    call read_nibble
    call data_nibble
    call read_nibble
    call data_nibble
    call read_nibble
    mov r1, crc
    cmp r0, r1
    jmp !z, bad_frame
    push block
    jmp sync_measure         ; CRC's final edge marks the next sync start

bad_frame:
    flag set ERROR
    jmp sync_measure
missing_edge:
    flag set ERROR
    jmp idle

read_nibble:
    ldi r1, GAP_TIMEOUT
    wait fall RX timeout r1
    jmp t, missing_edge
    mov r1, ticks
    mov r0, r1
    sub r0, r3
    mov r3, r1
    mov r1, r2
    shr r1, 1
    add r0, r1               ; round to the nearest sender unit
    ldi r1, 65524            ; bias = -12 in 16-bit arithmetic
nibble_divide:
    cmp r0, r2
    jmp c, nibble_done
    sub r0, r2
    add r1, 1
    cmp r1, 16
    jmp z, bad_frame         ; stops division at 28 units
    jmp nibble_divide
nibble_done:
    cmp r1, 16
    jmp !c, bad_frame        ; fewer than 12 units underflows the bias
    mov r0, r1
    ret

data_nibble:
    in r0, 4
    mov osr, r0
    out null, 28             ; align the nibble with the MSB
    out null, 1
    out null, 1
    out null, 1
    out null, 1
    ret
