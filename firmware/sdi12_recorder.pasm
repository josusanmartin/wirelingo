; SDI-12 data recorder (the bus master): break, marking, a command of 7E1
; characters at 1200 baud in SDI-12's inverted logic, release of the line, and
; the sensor's response with its timing measured. One core.
;
; Pins, at the 3.3 V side of the board's 5 V line driver and receiver (the
; SDI-12 line is a single 5 V wire, driven through 1 to 2 kohm, and the chip's
; pads are 3.3 V CMOS): TX = level to drive (define; also OUT_BASE, OUT_COUNT
; 1), DE = driver enable, 1 = driving (define), RX = the line's level (define;
; also IN_BASE). Levels are the line's own: low = marking = binary 1 = idle,
; high = spacing = binary 0; the firmware does the inversion. Out of reset
; both outputs are 0: released.
;
; Tick = 1/32 bit: CLKDIV 1250 at 48 MHz gives exactly 1200 baud (26.04 us).
;
; CRCCTRL must be 0x100001 (width 1, polynomial 1, IN_TAP): the CRC tap is the
; parity of each received character.
;
; Host protocol. TX FIFO: a command word, [7:0] = n characters, [8] = send a
; break first, [31:16] = W, the ticks to wait for the response's start bit
; (640 = 16.67 ms, the specification's wait before a retry); then ceil(n / 4)
; words of characters, 7 bits each, the first in [7:0]. Stage them with the
; command (the FIFO holds the command and 28 characters): the firmware waits
; for a missing word with the line marking. The parity bit is computed here.
; A command without a break is the host's choice (the specification allows it
; within 87 ms of marking, same sensor), and so are retries. A command word
; with [8:0] = 0 sends nothing and does not touch the line: it listens for W
; ticks (up to 1.7 s), for the service request a sensor sends by itself.
; Sequence: take the line (marking); with a break, 480 ticks (12.5 ms) of
; spacing and 336 ticks (8.75 ms) of marking, else 39 ticks of marking; the
; characters back to back; release at the end of the last stop bit; wait up
; to W ticks for a start bit; receive characters until the line has been
; marking for GAP ticks (8.85 ms from the middle of a stop bit).
; RX FIFO, in this order:
;   0x4000 | t      once, if a response started: its start bit was seen on the
;                   t-th tick of the wait, which begins 4 ticks after the release
;   [6:0] char | 0x100 framing error (stop bit not marking) | 0x200 parity error
;                   one per character received
;   0x8000 | count | 0x100 NORESP (no start bit) | 0x200 NOLF (the last
;                   character was not a clean line feed) | 0x400 GAP (more than
;                   1.66 ms of marking between two characters) | 0x800 OVERRUN
;                   (the RX FIFO was full: records were dropped)
; The host checks the address, the format and the optional CRC of the text.
;
; Limits: a sensor's bit rate may be off by about 4 % (the stop bit is sampled
; at its middle and the next start bit is looked for from 2 ticks later). No
; glitch filter: any rise of RX while waiting counts as a start bit. A
; response is taken as ended only by 8.33 ms of marking, so the end record
; comes 8.85 ms after the line feed. Break length and the marking after it
; are fixed here (.define BRK, MRK).
.program sdi12_recorder
.clkdiv 1250
.shift_out right
.shift_in right
.define BRK 480
.define MRK 336
.define GAP 340
.define GAPMAX 80                   ; 14 ticks to the end of the stop bit + 1.66 ms + 2
.define F_NORESP 0x100
.define F_NOLF 0x200
.define F_GAP 0x400
.define F_OVR 0x800
top:
    pull block
    out r2, 16                      ; n and the break flag
    out r0, 16                      ; W; the OSR is empty now: the characters follow
    mov isr, r0
    jmp !r2, listen
    pin TX, lo
    pin DE, hi                      ; take the line, marking
    mov r0, r2
    and r0, 0x100
    and r2, 0xFF
    jmp !r0, nobreak
    pin TX, hi                      ; break
    ldi r0, BRK - 3
brk:
    jmp r0--, brk
    pin TX, lo
    ldi r0, MRK - 37
mrk:
    jmp r0--, mrk
nobreak:
    nop                     [29]
chars:
    jmp !r2, sent
    pull ifempty block
    out r3, 8
    call tx_char
    sub r2, 1
    jmp chars
sent:
    nop                     [2]     ; the stop bit lasts its 32 ticks
    pin DE, lo                      ; release
    out null, 32                    ; drop what is left of the last word
listen:
    ldi r2, 0                       ; character count and flags
    mov r0, isr
    wait rise RX timeout r0         ; the response's start bit
    mov r1, ticks
    jmp t, noresp
    mov r3, isr
    sub r3, r0
    ldi r0, 0x4000
    or r3, r0                       ; the latency record
    jmp push_rec
bit:
    in pins, 1              [30]    ; a data bit or the parity bit, at its middle
    jmp r3--, bit
    in pins, 2                      ; the middle of the stop bit (2 pins: not fed to the parity)
    ldi r0, GAP
    wait rise RX timeout r0         ; the next start bit, or the end of the response
    mov r1, ticks
    jmp t, build
    cmp r0, GAP - GAPMAX
    jmp !c, build
    or r2, F_GAP
build:                              ; the record of the character just received
    in null, 22                     ; [6:0] data levels, [7] parity level, [8] stop level
    mov r3, isr
    xor r3, 0x7F
    and r3, 0x17F
    mov r0, crc                     ; 1: an odd number of high levels in data + parity
    shl r0, 9
    or r3, r0
    add r2, 1
    jmp t, last
push_rec:
    mov isr, r3
    jmp rxf, over
    push noblock
    jmp align
over:
    or r2, F_OVR
align:                              ; the first data bit's middle is 48 ticks after the edge
    mov r0, ticks
    sub r0, r1
    ldi r3, 38
    sub r3, r0
    wait 1 pin 15 timeout r3        ; P15 reads 0: a delay of r3 + 1 ticks
    mov isr, null
    mov crc, null
    ldi r3, 7
    jmp bit
last:                               ; GAP ticks of marking: the response is over
    mov isr, r3
    push block
    cmp r3, 0x0A
    jmp z, endrec
    or r2, F_NOLF
    jmp endrec
noresp:
    ldi r2, F_NORESP
endrec:
    ldi r0, 0x8000
    or r2, r0
    mov isr, r2
    push block
    jmp top
; ---- send r3[6:0]: start (spacing), 7 bits LSB first, even parity, stop
tx_char:
    pin TX, hi
    ldi r0, 6
    ldi r1, 0               [29]
tx_bit:
    mov pins, ~r3           [28]    ; binary 1 = low
    xor r1, r3
    shr r3, 1
    jmp r0--, tx_bit
    mov pins, ~r1           [31]    ; even parity
    pin TX, lo              [24]    ; stop
    ret
