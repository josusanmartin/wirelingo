; M-Bus master, data link layer (blind test round 2, docs/blind2/mbus.md):
; the digital side of a level converter. Source: "The M-Bus: A
; Documentation", M-Bus Usergroup, chapter 5 "Data Link Layer" (the text
; behind EN 1434-3 / EN 13757-2; the standard itself was not read).
;
; Line: asynchronous, 11-bit characters (start, 8 data bits least significant
; first, even parity, stop), idle = mark = high. TX = the converter's
; transmit input (OUT_BASE = TX, count 1; the host writes it high in PIN_OUT
; before the start), RX = its receive output (IN_BASE = RX). The converter
; may echo our own characters on RX: RX is not looked at while we send.
;
; Tick: TB = 16 ticks per bit, CLKDIV = f_clk / (16 * baud): 1250 at 2400
; baud and 48 MHz, 10000 at 300, 312.5 at 9600, 78.125 at 38400 (all exact
; in the 16.8 divider). The parity bit comes from the CRC tap used as a
; 1-bit parity register: the host writes CRCCTRL = 0x300001 (POLY 1, width
; 1, IN_TAP and OUT_TAP).
;
; Request: the host gives the bytes C, A [, CI, data...]; this program adds
; the frame around them: n = 2 is a short frame (10 C A CS 16), n >= 3 a
; control or long frame (68 L L 68 C A CI ... CS 16, L = n). CS is the sum
; of the n bytes. The characters go out back to back (11 bits each, "no
; pauses") as long as the host keeps the FIFO fed. Before a request the line
; must have been at mark for 33 bit times (IDLE); a line at space for 33 bit
; times, or one that is not quiet in 4 attempts, is reported and nothing is
; sent.
; Reply (if asked): from 2 bit times after our last stop bit, RX is watched
; for a start bit until 330 bit times + 50 ms after it (RTO ticks: a define,
; 330 * 16 + 0.8 * baud - 32). Characters are sampled at mid-bit, parity and
; stop bit checked, and the frame is parsed: E5, or 10 C A CS 16, or
; 68 L L 68 + L bytes + CS + 16, with the checksum, both length bytes, the
; second 68 and the final 16 checked. A character that does not follow
; within ICT ticks (2 character times) cuts the frame short.
;
; Host protocol. TX FIFO: header n | expect << 8 (n = 2..255), then
; ceil(n / 4) words of bytes, the first in [7:0].
; RX FIFO: one word per received character, [7:0] the byte, [8] its parity
; bit, [31] = 0; then always one end word, [31] = 1:
;   [15:0]  ticks left of the reply timeout when the start bit came: the
;           reply started 2 * 16 + RTO - this ticks after our last stop bit
;   [17:16] 1 = single character E5, 2 = short frame, 3 = long/control frame
;           (meaningless with [26], and 0 with [21] or [28])
;   [21]    the line was not idle (stuck at space or never quiet): nothing sent
;   [22]    the RX FIFO was full: a character word was dropped
;   [23]    the frame was cut short (ICT); also set when a wrong first
;           character, length or second 68 made the program take the rest
;           of the line as it came
;   [24]    a start or stop bit was wrong
;   [25]    parity error
;   [26]    format error: first character, L != L, second 68 or final 16
;   [27]    checksum error
;   [28]    no reply within the timeout
; A request without `expect` (a broadcast to address 255) gives the end word
; 0x80000000 when its last stop bit is out.
;
; r0 = bit counter / scratch / the received byte, r1 = checksum / idle
; attempts, r2 = expect, then status, r3 = bytes left / reply timeout.
; The OSR keeps the timeout's remaining ticks while a reply is received.
.program mbus_master
.shift_out right
.shift_in right
.out_pins TX 1
.in_pins RX
.define TB 16
.define IDLE 33 * TB                  ; ticks of mark before a request
.define ICT 22 * TB                   ; between two characters of a reply
.define F_BUSY 0x20
.define F_OVF 0x40
.define F_SHORT 0x80
.define F_FRAME 0x100
.define F_PAR 0x200
.define F_FMT 0x400
.define F_CS 0x800
.define F_NOREPLY 0x1000
top:
    pull block                        ; the header
    out r3, 8                         ; n
    out r2, 1                         ; expect a reply
    out null, 23                      ; OSR empty: the byte words follow
    jmp !r3, top
    ldi r1, 3                         ; 4 attempts
idle:
    ldi r0, IDLE
    wait 0 pin RX timeout r0          ; 33 bit times of mark
    jmp t, go
    ldi r0, IDLE
    wait 1 pin RX timeout r0          ; space: wait for mark again, 33 bit times at most
    jmp t, busy
    jmp r1--, idle
busy:                                 ; take the bytes that will not be sent
    pull ifempty block
    out null, 8
    sub r3, 1
    jmp r3, busy
    ldi r2, F_BUSY
    mov osr, null
    jmp end
go:
    ldi r1, 0                         ; checksum
    cmp r3, 3
    jmp c, short                      ; n < 3: a short frame
    ldi r0, 0x68
    mov osr, r0
    call tx_char
    mov osr, r3               [5]     ; L
    call tx_char
    mov osr, r3               [5]     ; L
    call tx_char
    ldi r0, 0x68              [4]
    mov osr, r0
    call tx_char
    out null, 24              [1]     ; OSR empty
data:
    pull ifempty block                ; the next 4 bytes
    mov r0, osr
    and r0, 255
    add r1, r0
    call tx_char
    sub r3, 1
    jmp r3, data
    mov osr, r1               [3]     ; the checksum
    call tx_char
    ldi r0, 0x16              [4]
    mov osr, r0
    call tx_char                      ; returns 7 ticks before the stop bit ends
    jmp !r2, sent
    ldi r2, 2                         ; status; the frame type starts as 2 (short)
    ldi r1, 0
    ldi r3, RTO               [2 * TB + 3]
    wait 0 pin RX timeout r3          ; first look: 2 bit times after our stop bit
    call !t, rx_now                   ; the first character
    jmp t, no_reply
    cmp r0, 0x10
    jmp z, is_short
    cmp r0, 0x68
    jmp !z, not_long
    call rx_char                      ; L
    mov osr, r3                       ; keep the timeout's ticks left
    mov r3, r0
    call rx_char                      ; L again
    cmp r0, r3
    jmp !z, bad
    call rx_char                      ; the second 68
    cmp r0, 0x68
    jmp !z, bad
    or r2, 1                          ; type 3
body:
    call rx_char                      ; C, A, CI, data
    add r1, r0
    sub r3, 1
    jmp r3, body
    call rx_char                      ; the checksum
    and r1, 255
    cmp r0, r1
    jmp z, cs_ok
    or r2, F_CS
cs_ok:
    call rx_char                      ; the stop character
    cmp r0, 0x16
    jmp z, end
    or r2, F_FMT
    jmp end
is_short:
    mov osr, r3
    ldi r3, 2                         ; C and A
    jmp body
not_long:
    mov osr, r3
    cmp r0, 0xE5
    jmp !z, bad
    xor r2, 3                         ; type 1
    jmp end
bad:                                  ; not a frame: take what follows until the line is quiet
    or r2, F_FMT
drain:
    call rx_char
    jmp drain
short:
    ldi r0, 0x10
    mov osr, r0
    call tx_char
    out null, 24                      ; OSR empty
    jmp data
sent:                                 ; no reply expected: done when the stop bit is
    mov osr, null             [6]
    jmp end
no_reply:
    ldi r2, F_NOREPLY
    mov osr, null
    jmp end
cut:                                  ; nothing for ICT ticks inside a frame
    or r2, F_SHORT
end:
    mov r0, osr
    in r0, 16                         ; ticks left
    ldi r0, 0x8000
    or r2, r0
    in r2, 16                         ; status above them, bit 31 set
    push block
    jmp top
; ---------------------------------------------------------------- subroutines
tx_char:                              ; OSR[7:0]: start, 8 data bits, parity, stop
    pin TX, lo                        ; start bit
    mov crc, null             [TB - 3]
    ldi r0, 7
txb:
    out pins, 1               [TB - 2]  ; a data bit (feeds the parity tap)
    jmp r0--, txb
    mov pins, crc             [TB - 1]  ; even parity
    pin TX, hi                [TB - 9]  ; stop bit: with ret and the caller's 7 ticks, TB
    ret
rx_char:                              ; r0 = the next character; status bits into r2
    ldi r0, ICT
    wait 0 pin RX timeout r0          ; its start bit
    jmp t, cut
rx_now:                               ; entered 2 ticks after the WAIT saw the line low
    mov crc, null             [TB / 2 - 3]
    jmp !pin RX, start_ok             ; the start bit's middle
    or r2, F_FRAME
start_ok:
    ldi r0, 7                 [TB - 3]
rxb:
    in pins, 1                [TB - 2]  ; a data bit at its middle (feeds the parity tap)
    jmp r0--, rxb
    in pins, 1                        ; the parity bit
    mov r0, crc
    jmp !r0, par_ok
    or r2, F_PAR
par_ok:
    in null, 23                       ; ISR = byte | parity bit << 8
    mov r0, isr
    jmp rxf, overflow
    push noblock
pushed:
    and r0, 255               [6]
    jmp pin RX, stop_ok               ; the stop bit, 2 ticks before its middle
    or r2, F_FRAME
stop_ok:
    ret
overflow:
    or r2, F_OVF
    mov isr, null
    jmp pushed
