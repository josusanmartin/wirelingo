; Sony SIRC infrared remote control, transmit and receive: blind test round
; 2, firmware only on the frozen chip (docs/blind2/sirc.md).
; No Sony document is public; the figures are the ones every description
; agrees on (SB-Projects, "Sony SIRC Protocol"): a 40 kHz carrier; a start
; burst of 2.4 ms; then bits, least significant first, each a 0.6 ms space
; and a burst of 0.6 ms (0) or 1.2 ms (1); 12 bits (7 command, 5 address),
; 15 (7, 8) or 20 (7, 5, 8 extended); a frame every 45 ms from start to
; start while the key is held.
;
; Two independent programs, each one core.
;
; sirc_tx. Pin IR (an LED driver, active high). 1 tick = 1/4 carrier period:
; CLKDIV 300 at 48 MHz is 6.25 us, exactly 40 kHz. The carrier is 1 tick on
; and 3 off (25 % duty). 0.6 ms is 24 carrier periods, 96 ticks.
; Host protocol, TX FIFO, one word per key press: [4:0] the number of bits
; (12, 15 or 20; any 1..20 is sent), [7:5] how many more times to send the
; frame (0..7), [27:8] the bits, the first sent in [8] (command in [14:8]).
; Every copy starts 7200 ticks (45 ms) after the one before; the next word's
; first frame starts 7205 ticks after the last copy if it is already waiting.
; r0 = loop counter / bit, r1 = bits left, r2 = the tick count at the frame's
; start, r3 = copies left; the word is kept in the ISR.
.program sirc_tx
.shift_out right
.define SP 87                         ; a space: SP + 9 ticks between bursts = 96
top:
    pull block
    mov isr, osr                      ; kept for the copies
    out null, 5
    out r3, 3                         ; copies after the first
frame:
    mov r2, ticks                     ; the frame's start
    mov osr, isr
    out r1, 5                         ; bits
    out null, 3
    ldi r0, 95                        ; the start burst: 96 periods, 2.4 ms
send:
    call burst
    jmp r1--, next                    ; a bit follows
    mov r0, ticks
    sub r0, r2                        ; ticks used
    ldi r2, 7200 - 6
    sub r2, r0
pad:
    jmp r2--, pad                     ; to 45 ms from the start
    jmp r3--, frame
    jmp top
next:
    ldi r0, SP
space:
    jmp r0--, space
    out r0, 1
    jmp !r0, zero
    ldi r0, 47                        ; a 1: 48 periods, 1.2 ms
    jmp send
zero:
    ldi r0, 23                        ; a 0: 24 periods, 0.6 ms
    jmp send
burst:                                ; r0 + 1 carrier periods of 4 ticks
    pin IR, hi
    pin IR, lo                [1]
    jmp r0--, burst
    ret

; sirc_rx. Pin IR: the output of a 40 kHz receiver module (TSOP4840 style),
; low while it sees a burst. 1 tick = 10 us: CLKDIV 480 at 48 MHz. Every
; interval is a level WAIT with a timeout, so nothing hangs. Windows
; (nominal in brackets): start burst 1.8..3.0 ms (2.4); a burst of
; 0.3..0.9 ms is a 0 (0.6), 0.9..1.5 ms a 1 (1.2); a space is up to
; SPMAX = 1.0 ms (0.6); GAP = 5 ms without a burst ends the frame. (A 20-bit
; frame of ones leaves 6.6 ms before its repeat, so the 10 ms SB-Projects
; suggests after 12 or 15 bits cannot be used after 20.) The receiver
; module may lengthen or shorten a burst by 4 carrier periods, 0.1 ms.
; Host protocol, RX FIFO, one word per frame: [19:0] the bits, the first
; received in [0]; [27:20] the number of bits; [28] not 12, 15 or 20 bits;
; [29] a space longer than SPMAX inside the frame; [30] a burst shorter than
; 0.3 ms; [31] a burst longer than 1.5 ms. With any of [31:28] set the frame
; is not to be used. A burst that is not a start burst is ignored.
; r0 = bits, r1 = flags, r2 = 1, r3 = timeouts.
.program sirc_rx
.shift_in right
.in_pins IR
.define SPMAX 93                      ; with the 7 ticks before the wait: 1.0 ms
.define GAP 500
idle:
    ldi r2, 1
    wait 0 pin IR                     ; a burst
    ldi r3, 298                       ; (2 ticks of the burst have gone by here, 3 at rx_burst)
    wait 1 pin IR timeout r3          ; the start burst ends by 3.0 ms
    jmp t, stuck
    cmp r3, 121                       ; 1.8 ms or more leaves <= 120
    jmp !c, idle                      ; shorter: not a start
    ldi r0, 0
    ldi r1, 0
    mov isr, null
space:
    ldi r3, SPMAX
    wait 0 pin IR timeout r3          ; the space
    jmp !t, rx_burst
    ldi r3, GAP - SPMAX - 10
    wait 0 pin IR timeout r3          ; longer: the frame's end, or a hole in it
    jmp t, end
    or r1, 0x200                      ; a hole
rx_burst:
    ldi r3, 147
    wait 1 pin IR timeout r3          ; the burst ends by 1.5 ms
    jmp t, long
    add r0, 1
    cmp r3, 61                        ; 0.9 ms or more leaves <= 60: a 1
    jmp c, one
    cmp r3, 121                       ; 0.3 ms or more leaves <= 120: a 0
    jmp c, zero
    or r1, 0x400                      ; a sliver
zero:
    in null, 1
    jmp space
one:
    in r2, 1
    jmp space
long:
    or r1, 0x800
    wait 1 pin IR
    jmp space
end:
    cmp r0, 12
    jmp z, count_ok
    cmp r0, 15
    jmp z, count_ok
    cmp r0, 20
    jmp z, count_ok
    or r1, 0x100
count_ok:
    ldi r3, 20
    sub r3, r0
    jmp c, word                       ; more than 20 bits: the data means nothing
align:
    jmp !r3, word
    in null, 1                        ; the first bit to [12] after 20 shifts
    sub r3, 1
    jmp align
word:
    and r0, 0xFF
    or r1, r0
    in r1, 12                         ; count and flags above the bits
    push block
    jmp idle
stuck:
    wait 1 pin IR                     ; a burst that never ends: wait for the line to rest
    jmp idle
