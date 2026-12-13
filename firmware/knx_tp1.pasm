; KNX TP1 bit-level node (the digital side of an analog-only KNX transceiver):
; blind test round 2, firmware only on the frozen chip (docs/blind2/knx-tp1.md).
; Sources: onsemi NCN5110 data sheet and ST STKNX data sheet (the pins),
; KNX 03_03_02 Data Link Layer General (the times), the KNX Association's
; tutorial "Serial Data Transmission and KNX Protocol" (the frame).
; A bit is 104 us (9600 bit/s). A 0 is an active pulse of 35 us, a 1 is
; nothing. A character is a start bit (0), 8 data bits LSB first, even
; parity, a stop bit (1), then 2 bit times of pause: 13 bit times. A frame
; ends with a check octet that makes every bit column odd. The receiver
; addressed answers 15 bit times after the frame with one character (ACK
; 0xCC, NAK 0x0C, BUSY 0xC0). A sender waits for 50 bit times of silence
; (53 at normal and low priority) and withdraws when it reads a 0 it did
; not send.
;
; Pins: TX to the transceiver (high for the 35 us of an active pulse:
; OUT_BASE = TX, OUT_COUNT = 1, low at rest), RX from it (high during any
; active pulse on the bus, our own included: IN_BASE = RX).
; 1 tick = 1/48 bit: CLKDIV 104.1667 at 48 MHz (104 + 43/256: 9599.9 bit/s).
; A pulse is 16 ticks, 34.7 us. CRCCTRL: POLY 0x01, width 8, IN_TAP (the
; register then holds the XOR of the octets, bit-reversed).
; Defines: TX, RX, AH and AL (this node's individual address, high and low
; octet, each bit-reversed).
;
; One loop does both directions: every character is read from RX bit by
; bit, and while flag TX is set the same loop also drives the bits of r2.
; So our own frames come back to the host like any other, a collision is a
; bit read that differs from the bit driven, and a sender that loses simply
; goes on as the receiver of the winner's frame.
;
; Host protocol. TX FIFO, all words of a frame in one burst: header
; [7:0] n (the octets without the check octet, 1..22), [8] wait 53 bit times
; instead of 50; then ceil(n / 4) words, the first octet in [7:0]. The frame
; is sent when the bus has been silent long enough, with the check octet.
; RX FIFO, for every frame on the bus, ours or not:
;   data words: [31:8] three octets, the first in [15:8]; [7:0] = 0. The last
;     data word has the 0..2 octets left over in its top end (always present).
;   end word: [7:0] 0x80; [15:8] the acknowledge character (0 if none came);
;     [23:16] the flags below; [31:24] the number of octets.
; Flags (global flags of the chip, F0..F7): 0 TX we drove the last character
; (with ACKPH: the acknowledge is ours); 1 OTHER the frame is not addressed to
; AH/AL as an individual address; 2 ERR a parity or framing error; 3 LOST we
; were sending and read a bit we did not send: the frame reported is the
; winner's and ours must be sent again; 4 OVF the RX FIFO was full; 5 ACKPH
; an acknowledge character was received or sent; 6 HACK set by the host
; during a frame: acknowledge it whatever its address (group addresses);
; 7 OWN we started this frame.
; We answer a frame of 6 octets or more that is addressed to us (or HACK):
; ACK if its check octet and parities are right, NAK if not.
;
; r0 = [0] parity, [8:1] octets so far, [13:9] octets still to send;
; r1 = scratch; r2 = the bits to drive (0xFFFF: none); r3 = bit counter,
; then the tick count at the character's end, from which the next start bit,
; the acknowledge and the 50 bit times are timed.
.program knx_tp1
.shift_out right
.shift_in right 24
.out_pins TX 1
.in_pins RX
.define TB 48
.define F_TX 0
.define F_OTHER 1
.define F_ERR 2
.define F_LOST 3
.define F_OVF 4
.define F_ACKPH 5
.define F_HACK 6
.define F_OWN 7
.define P1 10 * TB + 9                ; the character's start to `pst`, in ticks
; ---------------------------------------------------------------- between frames
quiet:                                ; 50 bit times of silence after the last character
    ldi r0, 0
    mov crc, null
    flag clr F_TX
    flag clr F_OTHER
    flag clr F_ERR
    flag clr F_LOST
    flag clr F_OVF
    flag clr F_ACKPH
    flag clr F_HACK
    flag clr F_OWN
    mov r1, ticks
    sub r1, r3                        ; ticks since the last character's `pst`
    ldi r2, 11 * TB - P1 + 50 * TB - 8
    sub r2, r1
    mov r1, r2
    ldi r2, 0xFFFF
    wait 1 pin RX timeout r1
    jmp t, free
    jmp char
free:                                 ; the bus is free: a start bit, or a frame from the host
    jmp !osre, pending
    jmp txne, take
    ldi r1, 20
    wait 1 pin RX timeout r1
    jmp t, free
    jmp char
take:
    pull block                        ; the header waits in the OSR until the bus is ours
pending:
    mov r1, osr
    and r1, 0x100
    jmp z, tx_begin
    ldi r1, 3 * TB - 16               ; normal and low priority: 3 bit times more
    wait 1 pin RX timeout r1
    jmp !t, char              [1]     ; someone else was first: receive it, the header stays
tx_begin:
    out r0, 8                         ; n
    out null, 24
    add r0, 1                         ; and the check octet
    shl r0, 9
    flag set F_TX
    flag set F_OWN
    pull block                        ; the first data word
    out r2, 8
    sub r0, 0x200
    pin TX, hi                [1]     ; the start bit
    jmp char
; ---------------------------------------------------------------- one character
; entered 3 ticks after the start bit began (ours, or seen on RX)
char:
    ldi r3, 6
    shr r0, 1
    shl r0, 1                 [2]     ; parity 0
    jmp !pin RX, noise                ; tick 8: the start pulse must be there
    nop                       [6]
    pin TX, lo                [TB - 18]   ; tick 16: 35 us
dbit_m1:
    nop
dbit:                                 ; data bits 0..6, tick 0 = the bit's start
    mov pins, ~r2             [7]     ; a pulse if we send a 0
    mov r1, ~pins                     ; tick 8: bit 0 = the bit on the bus
    in r1, 1                          ; into the word and the check (CRC tap)
    and r1, 1
    xor r0, r1                        ; parity
    xor r1, r2
    and r1, 1
    jmp !z, differ                    ; not the bit we drive
    shr r2, 1
d16:
    pin TX, lo                        ; tick 16
    jmp r3--, dbit            [TB - 18]
last:                                 ; data bit 7
    mov pins, ~r2             [7]
    mov r1, ~pins
    in r1, 1
    and r1, 1
    xor r0, r1
    xor r1, r2
    and r1, 1
    jmp !z, differ8
    nop
l16:
    pin TX, lo
    mov r2, r0                        ; bit 0: the parity bit to send
    jmp f F_TX, pd
    jmp pdl
pd:
    jmp parbit                [TB - 20]
pdl:
    ldi r2, 1                 [TB - 21]   ; not sending: no pulse
parbit:
    mov pins, ~r2             [7]
    mov r1, ~pins
    and r1, 1
    xor r0, r1                        ; r0 bit 0 = 0 when the parity is even
    xor r1, r2
    and r1, 1
    jmp !z, pdiffer
    jmp p16                   [1]
pdiffer:
    jmp !f F_TX, p16          [1]
    pin TX, lo                        ; a collision in the parity bit
    flag clr F_TX
    flag set F_LOST
    jmp stopchk               [TB - 12]
p16:
    pin TX, lo                [TB - 9]
stopchk:
    jmp pin RX, ferr                  ; tick 8 of the stop bit: a pulse is a framing error
pst:
    mov r3, ticks                     ; the time reference for what follows
; ---------------------------------------------------------------- after a character
    jmp f F_ACKPH, end_word           ; it was the acknowledge
    add r0, 2                         ; one more octet
    mov r1, r0
    and r1, 1
    jmp z, par_ok
    flag set F_ERR
par_ok:
    mov r1, r0
    and r1, 0x1FE
    cmp r1, 8
    jmp z, dst_hi
    cmp r1, 10
    jmp z, dst_lo
    cmp r1, 12
    jmp !z, filed
    mov r1, ::isr                     ; the sixth octet: its top bit says group address
    and r1, 1
    jmp z, filed
other:
    flag set F_OTHER
    jmp filed
dst_hi:
    mov r1, ::isr                     ; the last octet, bit-reversed, in [7:0]
    and r1, 0xFF
    cmp r1, AH
    jmp !z, other
    jmp filed
dst_lo:
    mov r1, ::isr
    and r1, 0xFF
    cmp r1, AL
    jmp !z, other
filed:
    jmp rxf, full
pushw:
    push iffull noblock               ; three octets: a data word
    jmp f F_TX, tx_next
    ldi r1, 3 * TB + 60               ; the next start bit is due 3 bit times after `pst`
    ldi r2, 0xFFFF
    wait 1 pin RX timeout r1
    jmp t, frame_end                  ; none within 2 bit times more: the frame is over
    jmp char
full:
    flag set F_OVF
    jmp pushw
tx_next:
    mov r1, r0
    shr r1, 9                         ; octets still to send, the check octet included
    jmp z, frame_end
    sub r0, 0x200
    cmp r1, 1
    jmp z, check
    pull ifempty noblock
    out r2, 8
    jmp tx_go
check:
    mov osr, ::crc                    ; the XOR of the octets, in OSR[31:24]
    out null, 24
    out r2, 8
    xor r2, 0xFF                      ; every bit column odd
tx_go:
    mov r1, ticks
    sub r1, r3
    ldi r3, 13 * TB - P1 - 5
    sub r3, r1
tx_wait:
    jmp r3--, tx_wait
    pin TX, hi                [1]     ; 13 bit times after the last start bit
    jmp char
; ---------------------------------------------------------------- after a frame
frame_end:
    jmp rxf, fe_full
fe_push:
    push noblock                      ; the octets left over (always a word)
    ldi r1, 0x80
    in r1, 8                          ; the end word's mark
    jmp f F_TX, listen                ; our frame: is it acknowledged?
    mov r1, r0
    shr r1, 1
    and r1, 0xFF
    cmp r1, 6
    jmp c, listen                     ; too short to be addressed to anyone
    jmp f F_HACK, answer
    jmp f F_OTHER, listen
answer:
    ldi r2, 0x0C                      ; NAK
    jmp f F_ERR, send_ack
    mov r1, crc
    cmp r1, 0xFF
    jmp !z, send_ack
    ldi r2, 0xCC                      ; ACK
send_ack:
    flag set F_TX
    flag set F_ACKPH
    mov r1, ticks
    sub r1, r3
    ldi r3, 11 * TB - P1 + 15 * TB - 5
    sub r3, r1
ack_wait:
    jmp r3--, ack_wait
    pin TX, hi                [1]     ; 15 bit times after the frame's last stop bit
    jmp char
fe_full:
    flag set F_OVF
    jmp fe_push
listen:
    flag clr F_TX                     ; only listening now
    flag set F_ACKPH
    mov r1, ticks
    sub r1, r3
    ldi r2, 11 * TB - P1 + 17 * TB    ; an acknowledge starts 15 bit times after the frame; 2 more are allowed
    sub r2, r1
    mov r1, r2
    ldi r2, 0xFFFF
    wait 1 pin RX timeout r1
    jmp t, no_ack
    jmp char
no_ack:
    flag clr F_ACKPH
    in null, 8
end_word:
    in flags, 8
    mov r1, r0
    shr r1, 1
    in r1, 8                          ; the end word is ready
    mov r1, r0                        ; a frame we lost or could not send: forget the rest of it
    shr r1, 9                         ; (before the host hears of it and pushes the frame again)
    jmp z, tell
drain:
    sub r1, 1
    jmp z, drained                    ; the last one would have been the check octet
    pull ifempty noblock
    out null, 8
    jmp drain
drained:
    out null, 32
tell:
    push block
    jmp quiet
; ---------------------------------------------------------------- rare paths
noise:                                ; no pulse 17 us after a start: not a character
    flag set F_ERR
    pin TX, lo
    mov r3, ticks
    jmp frame_end
ferr:
    flag set F_ERR
    jmp pst
differ:                               ; tick 15 of a data bit
    jmp !f F_TX, d16                  ; receiving: a 0 on the bus
    pin TX, lo                        ; sending: not our bit. Stop driving, go on receiving
    ldi r2, 0xFFFF
    flag clr F_TX
    flag set F_LOST
    jmp r3--, dbit_m1         [TB - 22]
    jmp last
differ8:
    jmp !f F_TX, l16
    pin TX, lo
    flag clr F_TX
    flag set F_LOST
    jmp pdl
