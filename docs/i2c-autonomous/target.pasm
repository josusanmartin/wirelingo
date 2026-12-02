; Replay an EEPROM-style register snapshot through SDA and SCL inputs.
; SDA is open drain. The target never drives SCL.
; r3 holds the pointer. The loader appends 64 big-endian table words.
.program i2c_snapshot
.shift_in left
.shift_out left
    ldi r3, 0
idle:
    pin SDA, hi
    wait fall SDA if pin SCL == 1
start:
    pin SDA, hi
    mov isr, null
    wait 0 pin SCL
    ldi r1, 7
    call rxbits
    mov r0, isr
    mov r2, r0
    shr r2, 1
    cmp r2, ADDRESS
    jmp !z, idle
    pin SDA, lo
    and r0, 1
    wait 1 pin SCL
    wait 0 pin SCL
    jmp r0, read_byte

    ; Accept one pointer byte. Extra data bytes see a released SDA (NACK).
    pin SDA, hi
    mov isr, null
    ldi r1, 7
    call rxbits
    mov r3, isr
    pin SDA, lo
    wait 1 pin SCL
    wait 0 pin SCL
    jmp idle

read_byte:
    ldi r0, table
    mov r2, r3
    shr r2, 2
    add r0, r2
    mov osr, [r0]
    mov r2, r3
    and r2, 3
    jmp !r2, send_msb
skip:
    out null, 8
    sub r2, 1
    jmp r2, skip
send_msb:
    out pins, 1
    ldi r1, 6
read_bit:
    wait 1 pin SCL
    wait 0 pin SCL
    out pins, 1
    jmp r1--, read_bit
    wait 1 pin SCL
    wait 0 pin SCL
    pin SDA, hi
    add r3, 1
    and r3, 0xff
    wait 1 pin SCL
    jmp pin SDA, master_nack
    wait 0 pin SCL
    jmp read_byte
master_nack:
    wait 0 pin SCL
    jmp idle

; Sample while SCL is high. A change on SDA before SCL falls ends the byte.
; On START the new address CALL replaces the abandoned return address.
; Recheck SCL on a changed SDA to allow data to change just after SCL falls.
rxbits:
    wait 1 pin SCL
    in pins, 1
    jmp pin SDA, bit_high
bit_low:
    jmp !pin SCL, received
    jmp !pin SDA, bit_low
    jmp pin SCL, idle
    jmp received
bit_high:
    jmp !pin SCL, received
    jmp pin SDA, bit_high
    jmp pin SCL, start
received:
    jmp r1--, rxbits
    ret
table:
