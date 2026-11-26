; AS-Interface master, the telegram layer: a 14-bit master request in
; Manchester-II at 6 us per bit, the master pause with its time-out, and the
; 7-bit slave response checked bit by bit. One core.
;
; What this is not: the modem. AS-i puts data on the 30 V supply pair as sin^2
; current pulses (alternating pulse modulation) and reads them back through
; comparators; that analog part, and the pulse-level checks that go with it,
; are an external transceiver (an AS-i IC in its master mode gives exactly the
; two signals used here). The chip sees that part's digital side:
;   TX (define; also OUT_BASE, OUT_COUNT 1): the Manchester-II send signal,
;      idle high, a 0 = high then low, a 1 = low then high. Use a
;      bidirectional pad (P0-P7) with a pull-up: it is released out of reset
;      and until the first request, so the line idles high from power-on. (An
;      output-only pad is low out of reset, which this signal reads as
;      sending.)
;   RX (define; also IN_BASE): the Manchester-II receive signal in the same
;      sense, idle high. It may carry an echo of TX up to 6.5 us late.
;
; Tick = 0.5 us (CLKDIV 24 at 48 MHz): 6 ticks per half bit, exact.
; CRCCTRL must be 0x100001 (width 1, polynomial 1, IN_TAP): the CRC tap is the
; parity of the received bits.
;
; Host protocol. TX FIFO: one word per request, bits [31:21] = CB, A4..A0,
; I4..I0 in the order sent. The start bit (0), the even parity bit over those
; 11 and the end bit (1) are added here. RX FIFO: one word per request:
;   [3:0]   I3..I0 of the slave response
;   [8]     END     the end bit was not 1
;   [9]     START   the start bit was not 0
;   [10]    PARITY  odd parity over the response
;   [11]    CODE    some bit did not have two different halves
;   [12]    LENGTH  the line was not idle in the bit time after the end bit
;   [13]    NORESP  no start bit within the master pause
;   [23:16] t       the middle of the response's start bit was seen on tick t
;                   of a wait that begins 12 ticks (one bit time) after the
;                   request's last bit ended: the pause was (t + 6) / 12 bit
;                   times, to within a tick. 127 with NORESP.
; The wait gives up 139 ticks (69.5 us) after the request ended: a start bit
; that begins within 10 bit times has its middle seen by then, with 6.5 us
; left for the transceiver's delay.
;
; Each bit of the response is sampled in the middle of both halves, 1.5 us
; and 4.5 us after the edge in the middle of the start bit, then every 3 us;
; there is no resynchronisation, so a slave's bit time may be off by about
; 3 % over the 7 bits. The next request's start bit begins at least 3 bit
; times after the response ended (the slave pause is 1.5 to 2).
.program asi_master
.clkdiv 24
.shift_out left
.shift_in left
.define TMO 127
top:
    pull block
    ldi r3, 0                       ; parity of the 11 bits
    ldi r0, 10
    pin TX, lo              [3]     ; start bit: its first half is the idle level
tx_bit:
    out r1, 1
    xor r3, r1
    mov pins, ~r1           [5]     ; first half
    mov pins, r1            [2]     ; second half: the bit
    jmp r0--, tx_bit
    nop                     [1]
    mov pins, ~r3           [5]     ; parity bit
    mov pins, r3            [5]
    pin TX, lo              [5]     ; end bit
    pin TX, hi              [5]     ; idle from here; the request ends 6 ticks on
    ldi r0, 1                       ; the start bit's first half was the idle level
    ldi r2, 1                       ; bit 0 stays 1 while every bit has two different halves
    ldi r3, 6
    mov isr, null
    mov crc, null           [6]     ; any echo of the request has had its last fall
    ldi r1, TMO
    wait fall RX timeout r1         ; the middle of the start bit
    jmp t, noresp
    mov osr, r1
half2:
    mov r1, pins                    ; the middle of a second half: the bit
    in r1, 1
    xor r0, r1
    and r2, r0              [1]
    jmp r3--, half1
    mov r0, pins            [5]     ; the bit time after the end bit: idle, twice
    mov r1, pins
    and r0, r1
    and r0, 1
    xor r0, 1                       ; LENGTH
    shl r0, 1
    and r2, 1
    xor r2, 1                       ; CODE
    or r0, r2
    shl r0, 1
    mov r1, crc
    xor r1, 1                       ; PARITY: ST = 0 and EB = 1 make the whole response odd
    or r0, r1
    shl r0, 1
    mov r3, isr                     ; ST I3 I2 I1 I0 PB EB
    mov r1, r3
    shr r1, 6
    or r0, r1                       ; START
    shl r0, 1
    mov r1, r3
    and r1, 1
    xor r1, 1                       ; END
    or r0, r1
    shl r0, 8
    shr r3, 2
    and r3, 15
    or r0, r3
reply:
    mov r1, osr
    ldi r2, TMO
    sub r2, r1                      ; t
    in r2, 16
    in r0, 16
    push block
    jmp top
noresp:
    ldi r0, 0x2000
    mov osr, r1                     ; 0: t = TMO
    jmp reply
half1:
    mov r0, pins                    ; the middle of a first half
    and r0, 1               [3]
    jmp half2
