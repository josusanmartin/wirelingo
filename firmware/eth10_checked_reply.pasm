; One-core 10BASE-T stop-and-wait responder, 50 MHz (5 clocks per bit).
; The line unit recovers Manchester on RXP. SHIFT_IN and SHIFT_OUT are right.
; IN_TAP and OUT_TAP both use CRC-32, polynomial 0x04C11DB7.
; One request at a time. Only a complete frame with a valid FCS, 64..1518
; bytes, matching EtherType and a little-endian field >= THRESHOLD can fire.
; BUSY stays high from acceptance until after TX. While waiting for quiet
; we ignore other traffic. The peer must stay off the wire during our reply.
; The optional nonblocking RX FIFO record is the returned 16-bit field.
; No host work after launch. See docs/eth10-checked-reply.md.
.program eth10_checked_reply
.define RXP 16
.define BUSY 10
.define IDL_TICKS 8
.define GUARD_TICKS 17
.define REST_TICKS 451
.define IFG_TICKS 473
.define QUIET_TICKS 200
.shift_in right
.shift_out right
; @assume clkdiv=1
; @deadline ifg from=defer.done to=first.done avoid=hear,discard stall=first:0..0 min=477 max=477 unit=tick reach=conditional "quiet RXP after TP_IDL until opening TD with an empty TX queue"
; @deadline ifg_retry from=resume.done to=first.done avoid=hear stall=first:0..0 min=477 max=477 unit=tick reach=conditional "quiet RXP after deferring to a second frame"

    pin BUSY, lo
idle:
    ldi r1, 0x5555               ; prime the first TX entry before reception
    mov osr, r1
frame:
    ldi r0, 2                    ; three chunks of alternating preamble
pre:
    in line, 16
    jmp t, frame
    mov r1, ::isr
    cmpw r1, 0xAAAA
    jmp !z, discard
    jmp r0--, pre
    in line, 16                  ; last 16 preamble/SFD bits
    jmp t, frame
    mov r1, ::isr
    cmpw r1, 0xAAAB
    jmp !z, discard

    mov crc, ~null
    ldi r0, 127                  ; DA, SA, EtherType and the first payload word
header:
    in line, 1
    jmp t, frame
    jmp r0--, header
    mov r1, isr
    cmpw r1, REQUEST_TYPE
    jmp !z, discard
    in null, 16                  ; a multi-bit shift leaves the CRC alone
    mov r2, isr
    cmpw r2, THRESHOLD
    jmp c, discard
    ldi r3, 16                   ; complete bytes received so far
    ldi r0, GUARD_TICKS          ; prime the quiet check during reception

next_byte:
    in line, 1
    jmp t, frame                 ; terminated with a bad residue or short length
got_first:
    add r3, 1
    cmpw r3, 1519
    jmp !c, discard
    in line, 1                   ; bit 1
    jmp t, frame
    in line, 1
    jmp t, frame
    in line, 1
    jmp t, frame
    in line, 1
    jmp t, frame
    in line, 1
    jmp t, frame
    in line, 1                   ; bit 6
    jmp t, frame
    cmp r3, 64                   ; IN updates T but preserves carry
    in line, 1                   ; bit 7
    jmp t, frame
    jmp c, next_byte

    ; Check at each byte boundary, before waiting for end. This overlaps
    ; the phase loop's end detection. A coincidental good residue inside a
    ; longer frame must still see more data and return to the byte loop.
    mov r1, crc
    cmpw r1, 0xDD7B
    jmp !z, next_byte
    mov r1, ::crc
    cmpw r1, 0x20E3              ; reversed 0xC704, upper 16 of 0xC704DD7B
    jmp !z, next_byte
    ldi r1, IDL_TICKS
    in line, 1
    jmp !t, got_first

    ; Don't mistake a split in a longer frame for TP_IDL after a good
    ; prefix. Demand TP_IDL high, a prompt fall, then quiet before BUSY.
    jmp !pin RXP, frame
defer:
    wait 0 pin RXP timeout r1
    jmp t, discard
    wait 1 pin RXP timeout r0    ; sample high on first attempt, one tick earlier
    jmp !t, discard
    pin BUSY, hi
    jmp pin RXP, hear            ; check again between the two timeouts
    ldi r1, REST_TICKS
    wait 1 pin RXP timeout r1
    jmp t, first
    jmp hear

discard:
    in line, 16
    jmp !t, discard
    jmp frame

hear:
    in line, 16                  ; ignore overlapping request, restart quiet timer
    jmp !t, hear
resume:
    wait 0 pin RXP
    ldi r1, IFG_TICKS
    wait 1 pin RXP timeout r1
    jmp !t, hear
first:
    out line, 16
    mov isr, r2                  ; save the field once, after commitment
    push noblock
    ldi r1, 0x5555
    mov osr, r1
    out line, 16
    mov osr, r1
    out line, 16
    ldi r1, 0xD555
    mov osr, r1
    out line, 16

    mov crc, ~null
    ldi r0, addresses
addr_word:
    mov osr, [r0]
addr_bit:
    out line, 1
    jmp !osre, addr_bit
    add r0, 1
    cmp r0, payload
    jmp !z, addr_word
    ldi r1, RESPONSE_TYPE
    mov osr, r1
    ldi r1, 15
type_bit:
    out line, 1
    jmp r1--, type_bit
    mov osr, r2                  ; return the verified field
    ldi r1, 15
field_bit:
    out line, 1
    jmp r1--, field_bit
payload_word:
    mov osr, [r0]
payload_bit:
    out line, 1
    jmp !osre, payload_bit
    add r0, 1
    cmp r0, tail
    jmp !z, payload_word
    mov osr, [r0]
    ldi r1, 30                   ; final 31 fixed bits, then one adjustable pad bit
tail_bit:
    out line, 1
    jmp r1--, tail_bit
    mov osr, ::crc
    mov osr, ~osr
    out line, 1                  ; pad = !CRC[31] forces feedback = 1
    mov osr, ::crc               ; CRC[0] is now 1, last complemented bit is 0
    mov osr, ~osr
    out line, 32                 ; FCS goes out without feeding the tap
quiet:
    ldi r1, QUIET_TICKS          ; 40 bit times, more than the remaining TX entries
    wait edge RXP timeout r1
    jmp !t, quiet
    pin BUSY, lo
    jmp idle

addresses:
    .data D0
    .data D1
    .data D2
payload:
    .data D4
    .data D5
    .data D6
    .data D7
    .data D8
    .data D9
    .data D10
    .data D11
    .data D12
    .data D13
tail:
    .data D14
