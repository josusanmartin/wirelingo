; PROFIBUS FDL frames on RS-485, the active (master) side of one message
; cycle: wait for the bus to be idle, send a request, receive and check the
; response. One core, 153 words.
; Read: the PROFIBUS Manual (M. Felser, felser.ch/profibus-manual: "UART
; coding", "Telegram formats", "Checksum", "Time relationships"), a secondary
; source; IEC 61158 / EN 50170 itself was not read.
;   Character: start (0), 8 data bits, even parity, stop (1); idle is 1; no
;   idle between the characters of a frame; at least 33 bits of idle (SYN)
;   before a request. Frames: SD1 (0x10) DA SA FC FCS ED; SD2 (0x68) LE LEr
;   SD2 DA SA FC DU.. FCS ED with LE = 3 + data bytes (4..249); SD3 (0xA2) DA
;   SA FC and 8 data bytes, FCS ED; SD4 (0xDC) DA SA (the token); SC (0xE5)
;   alone. FCS = the sum of DA, SA, FC and the data bytes, carries dropped;
;   ED = 0x16. A response starts min TSDR (11 bits) to max TSDR after the
;   request; the master waits the slot time TSL.
;
; Pins: TX = the transceiver's DI (OUT_BASE = TX, OUT_COUNT 1), DE = its
; driver enable (high while we send), RX = its RO with the receiver always on
; (IN_BASE = RX: the bus level, our own echo included). Before starting the
; core the host writes PIN_OUT with TX high.
; Tick: a bit is TB = 32 ticks, so CLKDIV = 48 MHz / (32 * bit rate): 1 for
; 1.5 Mbit/s, 3 for 500 k, 8 for 187.5 k, 16 for 93.75 k, 78.125 for 19.2 k
; and 156.25 for 9.6 k, all exact; 33 + 1/256 for 45.45 k (45449 bit/s,
; -0.002 %; a plain 33 gives 45454.5).
; 3, 6 and 12 Mbit/s would be 16, 8 and 4 clocks per bit: this program needs
; about 24 ticks of work between two characters, so they are out of reach.
; The host sets CRCCTRL = 0x300001: a 1-bit CRC with polynomial 1 fed by
; every 1-bit shift is the running parity of a character, so the parity bit
; is `mov pins, crc` when sending and one compare when receiving.
;
; Sending: the line must first be high for TSYN ticks. The firmware sees
; levels, not characters, and a character can end with 9 high bits (7 data
; bits, parity, stop), so TSYN is 42 bits: 33 bits of idle after any
; character's end, at the cost of up to 9 bit times per cycle. Then the
; driver is enabled one bit time ahead, the bytes go out with exactly 11 bits per character and no
; idle between them (every path from a stop bit to the next start bit is 6
; ticks and the stop bit is padded to TB with them), then the FCS computed
; here and ED, and the driver is released when the last stop bit ends.
; Receiving: the first start bit must come within TSL ticks. Each character
; is re-synchronised on its start bit and sampled at mid-bit (the stop bit a
; third into it); the next start bit must come within GAP ticks of the point
; where the receiver is armed again (about a quarter bit before the stop bit
; ends), so an idle of more than about three quarters of a bit ends the frame
; as broken. A parity error is noted and the frame goes on; a framing error
; ends it. The frame's length comes from its first characters
; (SD, and LE for SD2), not from silence.
;
; Host protocol. TX FIFO: a header word, then the frame's bytes without FCS
; and ED, 4 per word, first byte in [7:0]. Header: [7:0] the number of bytes
; under the FCS (DA SA FC and data; 0 for a token or SC), [10:8] the number of
; bytes before them (1 for SD1 and SD3, 4 for SD2: SD LE LEr SD, 3 for a
; token), [12] a response is expected. The whole request should be queued in
; one burst: the first byte leaves at least 43 bit times after the header
; arrives, and a word that comes late leaves an idle in the frame that
; nothing here detects. 7 words (28 bytes) follow the header in one FIFO
; load; a longer request needs the host to refill during the frame.
; RX FIFO: the response's characters as received, 4 per word, first in
; [7:0], pushed as each word fills; if the count is not a multiple of 4 the
; last word holds its k characters in its top k bytes. Then a status word:
; [7:0] characters received, [8] parity error, [9] framing error (a low stop
; bit, or a start bit gone at its middle), [10] the frame stopped early (no
; start bit within GAP), [11] FCS wrong, [12] ED wrong, [13] unknown start
; delimiter or a bad SD2 header (LE != LEr, LE outside 4..249, second SD2
; missing), [14] RX FIFO overflow (a word was dropped), [15] no response
; within TSL. Then global flag DONE is set: the host waits for it, reads the
; RX FIFO to the end (the last word is the status) and clears it. Without
; [12] in the header the status is 0 and nothing is received.
; r0 = bit counter and scratch, r1 = FCS when sending, flags and character
; count when receiving, r2 = scratch and the received byte, r3 = counts, and
; the received FCS sum in [15:8]. The header waits in the ISR while sending;
; the packed characters wait in the OSR while receiving.
;
; Limits: one message cycle per request, no retry, no token ring (GAP list,
; LAS, target rotation time), no DP state machine: Set_Prm, Chk_Cfg and
; Data_Exchange are frames the host builds and judges. min TSDR is not
; checked (a response before 11 bits is taken as it comes). A slave's role
; (answering within max TSDR) is not attempted.
.program profibus_fdl
.shift_out right
.shift_in right
.out_pins TX 1
.in_pins RX
.wrap_target
top:
    pull block                        ; the header
    mov r3, osr
    out null, 32                      ; OSR empty: the bytes follow
    flag clr DONE
    mov isr, r3                       ; kept for the expect bit
    mov r2, r3
    shr r2, 8
    and r2, 7
    sub r2, 1                         ; bytes before the FCS region, less 1
    and r3, 255                       ; bytes under the FCS
    ldi r1, 0                         ; the FCS
idle:
    ldi r0, TSYN
    wait 0 pin RX timeout r0          ; the line high for 42 bits: 33 of them idle
    jmp t, go
    wait 1 pin RX
    jmp idle
go:
    pin DE, hi                [TB - 2] ; driver on, one bit time ahead
    jmp raw_in
rawl:
    nop                       [2]
raw_in:
    pull ifempty block
    call tx_raw
    jmp r2--, rawl
    jmp !r3, sent                     ; a token or SC: no FCS, no ED
    sub r3, 1
    jmp body_in
bodyl:
    nop                       [2]
body_in:
    pull ifempty block
    call tx_sum
    jmp r3--, bodyl
    mov osr, r1               [3]     ; the FCS
    call tx_raw
    ldi r2, 0x16              [3]     ; ED
    mov osr, r2
    call tx_raw
    nop                       [1]
sent:
    nop                       [3]
    pin DE, lo                        ; the last stop bit ends here
; ---------------------------------------------------------------- response
    mov r3, isr
    and r3, 0x1000
    jmp z, quiet
    ldi r1, 0                         ; flags and character count
    mov osr, null
    ldi r0, TSL
    wait 0 pin RX timeout r0          ; the first start bit, within the slot time
    jmp t, no_resp
    call rx_first
    cmp r2, 0xE5
    jmp z, fin                        ; SC: the one-character acknowledgement
    ldi r3, 3
    cmp r2, 0x10
    jmp z, body                       ; SD1: DA SA FC
    ldi r3, 11
    cmp r2, 0xA2
    jmp z, body                       ; SD3: DA SA FC and 8 data bytes
    cmp r2, 0xDC
    jmp z, token                      ; SD4
    cmp r2, 0x68
    jmp !z, bad_sd
    call rx_char                      ; LE
    mov r3, r2
    call rx_char                      ; LEr
    cmp r2, r3
    jmp !z, bad_sd
    cmp r3, 4
    jmp c, bad_sd                     ; LE < 4
    cmp r3, 250
    jmp !c, bad_sd                    ; LE > 249
    call rx_char                      ; SD2 again
    cmp r2, 0x68
    jmp !z, bad_sd
body:
    call rx_char                      ; r3 = [15:8] the sum so far, [7:0] bytes left
    shl r2, 8
    add r3, r2
    sub r3, 1
    mov r2, r3
    and r2, 255
    jmp !z, body
    call rx_char                      ; FCS
    shr r3, 8
    cmp r2, r3
    jmp z, fcs_ok
    or r1, 0x800
fcs_ok:
    call rx_char                      ; ED
    cmp r2, 0x16
    jmp z, fin
    or r1, 0x1000
    jmp fin
token:
    call rx_char
    call rx_char
    jmp fin
bad_sd:
    ldi r0, 0x2000
    or r1, r0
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
; ---------------------------------------------------------------- subroutines
tx_sum:                               ; OSR[7:0] as a character, added to the FCS
    pin TX, lo                        ; start bit
    mov r0, osr
    and r0, 255
    add r1, r0
    jmp tx_go
tx_raw:                               ; OSR[7:0] as a character
    pin TX, lo                [4]     ; start bit
tx_go:
    mov crc, null                     ; even parity: start from 0
    ldi r0, 7                 [TB - 7]
txb:
    out pins, 1               [TB - 2] ; LSB first; the CRC tap follows the parity
    jmp r0--, txb
    mov pins, crc             [TB - 1] ; the parity bit
    pin TX, hi                [TB - 8] ; the stop bit: TB with the 6 ticks to the next start
    ret
rx_char:                              ; one character: r2 = the byte; r0 is used
    ldi r0, GAP
    wait 0 pin RX timeout r0          ; the next start bit
    jmp t, short
rx_first:
    mov isr, osr              [TB / 2 - 3]
    jmp pin RX, bad_start             ; the start bit's middle
    mov crc, null             [TB - 3]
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
    nop                       [13]
    jmp pin RX, stop_ok               ; the stop bit, a third into it
bad_start:
    or r1, 0x200                      ; framing error: the frame is given up
    jmp fin
stop_ok:
    ret
ovf:
    ldi r0, 0x4000
    or r1, r0
    jmp no_push
short:
    or r1, 0x400
    jmp fin
