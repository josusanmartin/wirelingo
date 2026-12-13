; Modbus ASCII client (master) framing: blind test round 2, firmware only on
; the frozen chip (docs/blind2/modbus-ascii.md).
; MODBUS over Serial Line V1.02 (modbus.org), 2.5.2: every byte travels as two
; ASCII characters, '0'-'9' 'A'-'F', high nibble first; a frame is ':' (0x3A),
; the address, the function and the data, the LRC (the two's complement of
; the sum of those bytes), CR LF. A character is 10 bits: start, 7 data bits
; LSB first, parity (even is the default), stop. Characters may be up to a
; second apart; a longer silence inside a frame is an error.
;
; Pins: TX = the transceiver's DI (OUT_BASE = TX, OUT_COUNT = 1), DE = its
; driver enable (high while we send), RX = its RO (IN_BASE = RX). TX must be
; high (PIN_OUT) before the core starts. TB ticks per bit (define, 192):
; CLKDIV = f_clk / (TB * baud): 13.0208 at 48 MHz for 19200 baud (the divider
; gives 13 + 5/256: 19201.9 baud, +0.01 %), 26.0417 for 9600.
; PAR: 0 even parity, 1 odd. Timeouts, in loops of TO_T + 4 ticks: RT_N before
; the response's first character, ICT_N between characters. The defaults are
; for 19200 baud (3 686 400 ticks per second): 61440 ticks per loop, 60 loops
; per second; ICT_N = 61 is 1.0167 s from the middle of a stop bit, so a gap
; of exactly 1 s passes and one of 1.02 s does not (by count; the tests run
; shorter timeouts).
;
; Request. TX FIFO: header n | expect << 8 (n = 1..255 bytes: address,
; function, data; no LRC), then ceil(n / 4) words with the first byte in
; [31:24]. The firmware sends ':', two characters per byte, the LRC it
; computed, CR, LF, and releases the driver after the last stop bit. Without
; expect (a broadcast) nothing comes back to the host.
; Response (if expect). RX FIFO, every word [15:0] = status:
;   [15:8] the running sum of the bytes (0 after a correct LRC), [1:0] nibbles
;   waiting, [2] parity error, [3] framing error (a low stop bit), [4] a
;   character that is not ':' CR or a hex digit, [5] a data word was lost (the
;   RX FIFO was full), [6] no ':' seen yet, [7] 0 = data word, 1 = end word.
;   data word: [31:16] two bytes, the first in [31:24].
;   end word:  [19:16] why: 0 CR LF received, 1 no response, 2 a silence
;     longer than the timeout, 3 CR not followed by LF, 4 not an end: a ':'
;     arrived inside a frame, forget every word before this one; | 8 when the
;     frame is good (CR LF, sum 0, whole bytes, none of the errors [4:2]).
;     [31:20] the k = 0..3 nibbles waiting (status [1:0]), the first highest.
; The response includes its LRC byte; a ':' restarts the frame as the
; specification's receive diagram says. test/model/modbus_ascii_device.py has
; the host side (request_words, Response).
;
; r0 = bit counter / timeout loops, r1 = character / nibble, r2 = scratch /
; status, r3 = count and LRC (sending), parity and scratch (receiving). While
; receiving, the status lives in the OSR between characters and the ISR
; collects nibbles.
.program modbus_ascii
.shift_out left
.shift_in left
.out_pins TX 1
.in_pins RX
.define ST_PAR 4
.define ST_FRAME 8
.define ST_BAD 16
.define ST_LOST 32
.define ST_HUNT 64
.define ST_END 128
top:
    pull block                        ; the header
    mov isr, osr                      ; kept for the expect bit
    mov r3, osr
    and r3, 255                       ; n; the sum starts at 0 in r3[15:8]
    out null, 32                      ; OSR empty: the data words follow
    pin DE, hi                        ; driver on (TX is high: idle)
    ldi r1, 0x3A
    call tx_char                      ; ':'
more:
    pull ifempty block                ; the next 4 bytes
byte:
    out r1, 4                         ; high nibble
    mov r2, r1
    shl r2, 12
    add r3, r2                        ; sum += nibble << 4, in r3[15:8]
    call tx_hex
    out r1, 4                         ; low nibble
    mov r2, r1
    shl r2, 8
    add r3, r2
    call tx_hex
    sub r3, 1                         ; one byte fewer; a borrow only after the LRC (r3 was 0)
    jmp c, trailer
    mov r2, r3
    and r2, 255
    jmp !z, more
    mov r1, r3                        ; every byte sent: the LRC is -sum
    shr r1, 8
    xor r1, 255
    add r1, 1
    and r1, 255
    mov osr, r1
    out null, 24                      ; the LRC in OSR[31:24]: one more byte (the sum becomes 0)
    jmp byte
trailer:
    ldi r1, 0x0D
    call tx_char                      ; CR
    ldi r1, 0x0A
    call tx_char                      ; LF
    pin DE, lo                        ; driver off after the last stop bit
    mov r2, isr
    and r2, 256
    jmp z, top                        ; a broadcast: no response
; ---------------------------------------------------------------- response
    mov isr, null
    ldi r2, ST_HUNT                   ; status: waiting for ':'
    mov osr, r2
    ldi r0, RT_N - 1                  ; the response timeout
    call rx_char
    jmp rx_got
rx_loop:
    mov osr, r2
rx_next:
    ldi r0, ICT_N - 1                 ; the inter-character timeout
    call rx_char
rx_got:
    cmp r1, 0x3A
    jmp z, colon
    mov r3, r2
    and r3, ST_HUNT
    jmp !z, rx_loop                   ; before the ':': not ours
    cmp r1, 0x0D
    jmp z, cr
    sub r1, 0x30                      ; '0' -> 0
    cmp r1, 10
    jmp c, hex
    sub r1, 17                        ; 'A' -> 0
    cmp r1, 6
    jmp c, hexa
    or r2, ST_BAD                     ; not a hex digit
    jmp rx_loop
hexa:
    add r1, 10
hex:
    in r1, 4                          ; the nibble into the word
    mov r3, r2
    and r3, 1
    jmp !z, low                       ; odd: a byte's low nibble
    shl r1, 4
low:
    shl r1, 8
    add r2, r1                        ; the sum, in status[15:8]
    mov r3, r2
    and r3, 3
    cmp r3, 3
    jmp z, full
    add r2, 1                         ; one more nibble waiting
    jmp rx_loop
full:
    sub r2, 3                         ; two bytes: a data word
    in r2, 16
    jmp rxf, lost
    push noblock
    jmp rx_loop
lost:
    mov isr, null
    or r2, ST_LOST
    jmp rx_loop
colon:
    mov r3, r2
    and r3, ST_HUNT
    jmp !z, fresh                     ; the frame's first ':'
    mov osr, r2
    ldi r1, 4                         ; a ':' inside a frame: tell the host to start again
    call emit
fresh:
    mov isr, null
    ldi r2, 0
    jmp rx_loop
cr:
    mov osr, r2
    ldi r0, ICT_N - 1
    call rx_char                      ; the LF
    cmp r1, 0x3A
    jmp z, colon                      ; a new frame instead
    mov osr, r2
    ldi r3, 3
    cmp r1, 0x0A
    jmp !z, end_r3                    ; CR without LF
    ldi r3, 0
    mov r1, r2
    and r1, ST_PAR | ST_FRAME | ST_BAD | 1
    jmp !z, end_r3                    ; an error, or half a byte
    mov r1, r2
    shr r1, 8
    jmp !z, end_r3                    ; the LRC does not close the sum
    ldi r3, 8                         ; a good frame
end_r3:
    mov r1, r3
end_word:                             ; r1 = why
    call emit
    jmp top
emit:                                 ; push an end word: nibbles waiting, r1, the status
    mov r2, osr
    or r2, ST_END
    in r1, 4
    in r2, 16
    push block
    ret
; ---------------------------------------------------------------- subroutines
rx_char:                              ; r0 = timeout loops - 1. Returns r1 = the character, r2 = the status
    ldi r3, TO_T
    wait 0 pin RX timeout r3          ; a start bit
    jmp !t, rx_start
    jmp r0--, rx_char
    ldi r1, 2                         ; silence
    mov r2, osr
    and r2, ST_HUNT
    jmp z, end_word
    ldi r1, 1                         ; no ':' at all: no response
    jmp end_word
rx_start:
    ldi r1, 0                 [TB / 2 - 2]
    jmp pin RX, rx_char               ; the start bit's middle: not low any more, noise
    ldi r3, PAR
    ldi r0, 7                 [TB - 3]
rbit:
    mov r2, pins                      ; 7 data bits LSB first, then the parity bit
    and r2, 1
    xor r3, r2
    shl r2, 7
    shr r1, 1
    or r1, r2                 [TB - 7]
    jmp r0--, rbit
    mov r2, osr                       ; (the stop bit's middle is the next instruction)
    jmp pin RX, stop_ok
    or r2, ST_FRAME
stop_ok:
    and r3, 1
    jmp z, par_ok
    or r2, ST_PAR
par_ok:
    and r1, 0x7F
    ret
tx_hex:                               ; r1 = a nibble: send its character
    cmp r1, 10
    jmp c, digit
    add r1, 7
digit:
    add r1, 0x30
tx_char:                              ; r1 = a 7-bit character: start, data, parity, stop
    pin TX, lo                        ; start bit
    ldi r2, PAR
    ldi r0, 6                 [TB - 3]
txb:
    mov pins, r1                      ; LSB first
    xor r2, r1
    shr r1, 1                 [TB - 4]
    jmp r0--, txb
    mov pins, r2              [TB - 1] ; parity
    pin TX, hi                [TB - 2] ; stop bit
    ret
