; HART master, one transaction: the frame layer and the 1200 bit/s
; characters, on the digital side of a Bell 202 modem. One core, 172 words.
; The modem is either an external HART modem IC (TXD, RTS, RXD, CD on pads)
; or the two other cores running hart_fsk_tx and hart_fsk_rx (the same four
; signals on virtual pins). With a modem IC this is a 1200 baud UART with a
; frame parser, and the modem holds the protocol's difficulty.
; Read (secondary sources; the HART specifications HCF_SPEC-081 and -054
; were not read): TI application note SLAAEH0, "A Basic Guide to the HART
; Protocol" (1.5.2: start bit, 8 data bits LSB first, odd parity, stop bit;
; 1.5.3: preamble of 5 to 20 bytes 0xFF, delimiter, address of 1 or 5 bytes,
; expansion bytes, command, byte count, data, check byte = XOR of all bytes
; from the delimiter to the last data byte; delimiter bit 7 = long address,
; bits 6:5 = number of expansion bytes); FieldComm Group support article
; "How is Character Time calculated?" (slave time-out STO 28 character
; times, 256.7 ms; a gap between two characters must be under one character
; time; a message starts at two 0xFF followed by a delimiter).
;
; Pins (defines): TXD = OUT_BASE (OUT_COUNT 1), RTS (high while we send: the
; modulator's enable; an active-low modem input needs an inverter), RXD =
; IN_BASE (the demodulated data, idle high), CD (carrier detect, high).
; Tick: a bit is TB = 64 ticks: CLKDIV 625 at 48 MHz for 1200 bit/s, exact.
; The host sets CRCCTRL = 0x300001: a 1-bit CRC with polynomial 1 fed by
; every 1-bit shift is the running parity; preset to 1 it gives odd parity.
;
; Sending: waits for CD low (nobody else's carrier; gives up after STO),
; raises RTS, sends one bit time of mark, the preambles, the frame's bytes and
; the check byte computed here, and drops RTS when the last stop bit ends.
; Characters follow each other within 7 ticks (0.11 bit) of the stop bit.
; Receiving: CD must rise within STO ticks. Characters are then taken until
; two clean 0xFF in a row are followed by another byte, the delimiter (at
; most HUNT characters are tried). From the delimiter the frame's length is
; followed: address (1 or 5), expansion bytes, command, byte count, that
; many data bytes, check byte. Each character is re-synchronised on its start
; bit and every bit sampled at its middle; the next start bit must come
; within GAP ticks (11.5 bits from the middle of the stop bit).
;
; Host protocol. TX FIFO: a header word, then the frame's bytes from the
; delimiter to the last data byte (no preamble, no check byte), 4 per word,
; first byte in [7:0]. Header: [7:0] the number of those bytes, [12:8] the
; number of preamble bytes (5..20), [13] a response is expected.
; RX FIFO: the response's characters from the delimiter on, 4 per word,
; first in [7:0], pushed as each word fills; if the count is not a multiple
; of 4 the last word holds its k characters in its top k bytes. Then a
; status word: [7:0] characters from the delimiter on, [8] parity error, [9]
; framing error, [10] the message was cut (no start bit within GAP; with 0
; characters: carrier but no message), [11] check byte wrong, [12] the line
; was busy for STO and nothing was sent, [13] no start of message in HUNT
; characters, [14] RX FIFO overflow, [15] no carrier within STO. Then global
; flag DONE is set: the host waits for it, reads the RX FIFO to the end (the
; last word is the status) and clears it.
;
; Limits: one transaction per request, no retry. The bus arbitration timers
; of a HART master (RT1, RT2, HOLD) are not kept: the host decides when to
; send, and the firmware only refuses to talk over a carrier. Burst frames
; are not looked for; one that arrives while a response is awaited is taken
; as the response (the host sees its delimiter). The delimiter's frame type
; and the address are not checked here: the host has them in the data.
.program hart_master
.shift_out right
.shift_in right
.out_pins TXD 1
.in_pins RXD
.wrap_target
top:
    pull block                        ; the header
    mov r3, osr
    out null, 32                      ; OSR empty: the bytes follow
    flag clr DONE
    mov isr, r3                       ; kept for the expect bit
    ldi r0, STO
    wait 0 pin CD timeout r0          ; not over somebody's carrier
    jmp t, busy
    pin RTS, hi               [TB - 1] ; carrier on: a bit time of mark
    mov r2, r3
    shr r2, 8
    and r2, 31
    sub r2, 1                         ; preamble bytes, less 1
pre:
    mov osr, ~null                    ; 0xFF
    call tx_raw
    jmp r2--, pre
    out null, 24                      ; OSR empty again
    and r3, 255
    sub r3, 1                         ; frame bytes, less 1
    ldi r1, 0                         ; the check byte
body:
    pull ifempty block
    call tx_sum
    jmp r3--, body
    mov osr, r1
    call tx_raw                       ; the check byte
    pin RTS, lo                       ; carrier off: the last stop bit has ended
; ---------------------------------------------------------------- response
    mov r3, isr
    ldi r0, 0x2000
    and r3, r0
    jmp z, quiet
    ldi r0, STO
    wait 1 pin CD timeout r0          ; the device's carrier
    jmp t, no_resp
    ldi r3, HUNT
ha:                                   ; no 0xFF yet
    jmp r3--, ha1
    jmp no_som
ha1:
    ldi r1, 0
    mov osr, null
    call rx_char
    cmp r1, 1
    jmp !z, ha                        ; an error: not a preamble character
    cmp r2, 0xFF
    jmp !z, ha
hb:                                   ; one 0xFF
    jmp r3--, hb1
    jmp no_som
hb1:
    ldi r1, 0
    mov osr, null
    call rx_char
    cmp r1, 1
    jmp !z, ha
    cmp r2, 0xFF
    jmp !z, ha
hc:                                   ; two or more: the next other byte is the delimiter
    jmp r3--, hc1
    jmp no_som
hc1:
    ldi r1, 0
    mov osr, null
    call rx_char
    cmp r1, 1
    jmp !z, ha
    cmp r2, 0xFF
    jmp z, hc
    mov r3, r2                        ; the delimiter: character 1, already packed
    shl r3, 8
    or r3, r2                         ; [15:8] the check so far, [7:0] the delimiter for now
    call rx_char                      ; the first address byte
    shl r2, 8
    xor r3, r2
    mov r0, r3
    shr r0, 5
    and r0, 3                         ; expansion bytes
    add r0, 1                         ; and the command
    mov r2, r3
    and r2, 0x80
    jmp z, addr1
    add r0, 4                         ; a long address: four more bytes
addr1:
    shr r3, 8
    shl r3, 8
    add r3, r0                        ; [7:0] characters before the byte count
hdr:
    call rx_char
    shl r2, 8
    xor r3, r2
    sub r3, 1
    mov r2, r3
    and r2, 255
    jmp !z, hdr
    call rx_char                      ; the byte count
    mov r0, r2
    shl r2, 8
    xor r3, r2
    add r3, r0                        ; [7:0] data bytes to come
    jmp !r0, chk
data:
    call rx_char
    shl r2, 8
    xor r3, r2
    sub r3, 1
    mov r2, r3
    and r2, 255
    jmp !z, data
chk:
    call rx_char                      ; the check byte: the XOR of everything is 0
    shl r2, 8
    xor r3, r2
    jmp !r3, fin
    or r1, 0x800
fin:
    mov r0, r1
    and r0, 3
    jmp z, st
    mov isr, osr                      ; the last characters, in the top bytes
    push block
st:
    mov isr, r1
    push block                        ; the status word
    flag set DONE
.wrap
quiet:
    ldi r1, 0
    jmp st
no_resp:
    ldi r1, 0x8000
    jmp st
no_som:
    ldi r1, 0x2000
    jmp st
busy:                                 ; drop the request's bytes: nothing is sent
    and r3, 255
    sub r3, 1
drop:
    pull ifempty block
    out null, 8
    jmp r3--, drop
    ldi r1, 0x1000
    jmp st
; ---------------------------------------------------------------- subroutines
tx_sum:                               ; OSR[7:0] as a character, into the check byte
    pin TXD, lo                       ; start bit
    mov r0, osr
    and r0, 255
    xor r1, r0
    jmp tx_go
tx_raw:                               ; OSR[7:0] as a character
    pin TXD, lo               [4]     ; start bit
tx_go:
    mov crc, ~null                    ; odd parity: start from 1
    ldi r0, 7                 [TB - 7]
txb:
    out pins, 1               [TB - 2] ; LSB first; the CRC tap follows the parity
    jmp r0--, txb
    mov pins, crc             [TB - 1] ; the parity bit
    pin TXD, hi               [TB - 2] ; the stop bit
    ret
rx_char:                              ; one character: r2 = the byte; r0 is used
    ldi r0, GAP
    wait 0 pin RXD timeout r0         ; the next start bit
    jmp t, short
    mov isr, osr              [TB / 2 - 3]
    jmp pin RXD, bad_start            ; the start bit's middle
    mov crc, ~null            [TB - 3]
    ldi r0, 7
rbit:
    mov r2, pins                      ; a data bit's middle, LSB first
    in r2, 1                          ; into the ISR (and the parity)
    jmp r0--, rbit            [TB - 3]
    mov r2, pins                      ; the parity bit's middle
    mov r0, crc
    xor r0, r2
    and r0, 1
    jmp z, par_ok
    or r1, 0x100                      ; parity error
par_ok:
    mov osr, isr                      ; the characters so far, this one on top
    in null, 24
    mov r2, isr                       ; this one's byte
    add r1, 1
    mov r0, r1
    and r0, 3
    jmp !z, no_push
    jmp rxf, ovf
    mov isr, osr
    push noblock                      ; 4 characters: a word
no_push:
    nop                       [TB - 14]
    jmp pin RXD, stop_ok              ; the stop bit's middle
bad_start:
    or r1, 0x200                      ; framing error
stop_ok:
    ret
ovf:
    ldi r0, 0x4000
    or r1, r0
    jmp no_push
short:
    or r1, 0x400
    jmp fin
