; RDM controller on a DMX512 line (blind test round 2, docs/blind2/rdm.md).
; ANSI E1.20-2010: section 3 (timing, Tables 3-1 to 3-4), 6.2 (packet,
; checksum), 7.5 (the DISC_UNIQUE_BRANCH response).
;
; Line: 250 kbit/s, 8N2, least significant bit first, idle = mark = high.
; Pins (defines): TX = the RS-485 transceiver's DI (OUT_BASE = TX, count 1),
; DE = its driver enable (high while we drive), RX = its RO (IN_BASE = RX;
; our own slots may or may not be echoed there: RX is not looked at while we
; send). The host writes TX high in PIN_OUT before the start.
; Tick: 0.5 us (CLKDIV 24 at 48 MHz, exact), 8 ticks per bit.
;
; Request: driver on, BREAK 184 us (Table 3-1: 176 to 352), MARK AFTER
; BREAK 16 us (12 to 88), the host's n slots back to back (44 us each) and
; the 16-bit additive checksum of them, computed here, high byte first. The
; first 4 slots are taken from the FIFO before the BREAK starts; after that
; a late host stretches the mark between two slots (Table 3-1 allows 2 ms
; for one, 76 us on average). With a response expected the driver goes off
; at the end of the second stop bit of the last slot (3.1.3: within 88 us).
;
; Response, mode 1 (with BREAK): RX is watched for 2.8 ms from the end of
; our packet (Table 3-2). The BREAK must last 88 us at least (shorter: not a
; BREAK) and 400 us at most (Table 3-1 receive: 88 to 352). Then slots: the
; third is the message length LEN; LEN + 2 slots are taken and their
; checksum verified. A slot that does not start within 2.1 ms of the one
; before (Table 3-1, receive) cuts the packet short.
; Response, mode 2 (DISC_UNIQUE_BRANCH, no BREAK): any fall of RX within
; 2.8 ms is a response. Up to 7 preamble slots FE, the separator AA, 12
; slots of encoded UID and 4 of encoded checksum (7.5, Table 7-1): the
; checksum is decoded here (pairs ANDed) and compared with the sum of the 12.
; The 16 encoded slots go to the host as they came; it ANDs the UID pairs.
; Anything else on the line (a collision) ends as a format, framing or
; checksum flag: "activity, no valid response".
; Before the end word the program waits out Table 3-2's spacing, so that the
; next request cannot start early: 176 us after a response or a broadcast,
; 3.0 ms after a request nobody answered, 5.8 ms after a discovery request.
;
; Host protocol. TX FIFO: header n | mode << 9 (n = 1..511 slots from the
; START code on, without the checksum; mode 0 = no response expected, 1 =
; response with BREAK, 2 = discovery response), then ceil(n / 4) words of
; slots, the first in [7:0]. The RX FIFO must be empty before a request.
; RX FIFO, when RX moved inside the window: first a word with the ticks left
; of the 2.8 ms (5596 - this + 4 = ticks from the end of our packet to the
; response's first edge), then one word per slot received, [7:0]; all with
; [31] = 0. Then always one end word, [31] = 1:
;   [16] discovery mode             [20] cut short (2.1 ms between slots)
;   [17] no response in 2.8 ms      [21] BREAK shorter than 88 us or longer than 400 us
;   [18] checksum wrong             [22] RX FIFO was full, a slot word lost
;   [19] a start or stop bit wrong  [23] discovery: not FE.. AA at the start
;
; r0 = bit counter / the slot, r1 = checksum, r2 = mode, then flags, r3 =
; slots left / timeout / scratch. The OSR keeps the time our packet ended.
.program rdm_ctrl
.clkdiv 24
.shift_out right
.shift_in right
.out_pins TX 1
.in_pins RX
.define TB 8
.define RTO 5596                      ; 2.8 ms from the end of our packet (first look 4 ticks after it)
.define IST 4200                      ; 2.1 ms between the slots of a response
.define BRKMAX 794                    ; 400 us (first look 6 ticks into the BREAK)
.define F_NONE 2
.define F_CS 4
.define F_FRAME 8
.define F_SHORT 16
.define F_BREAK 32
.define F_OVF 64
.define F_FMT 128
top:
    pull block                        ; the header
    out r3, 9                         ; n
    out r2, 2                         ; mode
    out null, 21
    jmp !r3, top
    pull block                        ; the first 4 slots, before the BREAK starts
    ldi r1, 0                         ; checksum
    pin DE, hi                [1]     ; driver on, mark
    pin TX, lo                [255]   ; BREAK: 368 ticks = 184 us
    nop                       [111]
    pin TX, hi                [26]    ; MARK AFTER BREAK: 32 ticks = 16 us
    jmp first
slot:
    pull ifempty block                ; the next 4 slots
first:
    mov r0, osr
    and r0, 255
    add r1, r0
    call tx_slot
    sub r3, 1
    jmp r3, slot
    mov r0, r1
    shr r0, 8
    mov osr, r0               [1]
    call tx_slot                      ; checksum high
    mov osr, r1               [5]
    call tx_slot                      ; checksum low; returns 7 ticks before the packet ends
    mov r0, ticks
    mov osr, r0               [4]     ; the time our packet ends (less 7 ticks)
    jmp !r2, bcast
    pin DE, lo                        ; driver off as the second stop bit ends
    sub r2, 1                         ; flags; bit 0 = discovery mode
    jmp r2, dub_wait
    ldi r3, RTO
    wait 0 pin RX timeout r3          ; the response's BREAK
    jmp t, none
    in r3, 16
    in null, 16
    push noblock                      ; the ticks that were left
    ldi r0, BRKMAX
    wait 1 pin RX timeout r0          ; the end of the BREAK
    jmp t, bad_break
    cmp r0, BRKMAX - 169
    jmp !c, bad_break                 ; under 88 us
    ldi r1, 0
    call rx_slot                      ; START code
    add r1, r0
    call rx_slot                      ; sub-START code
    add r1, r0
    call rx_slot                      ; message length
    add r1, r0
    mov r3, r0
    sub r3, 4                         ; LEN - 3 more slots
body:
    call rx_slot
    add r1, r0
    jmp r3--, body
    call rx_slot                      ; checksum high
    shl r0, 8
    sub r1, r0
    call rx_slot                      ; checksum low
    sub r1, r0
    jmp !r1, answered
    or r2, F_CS
answered:                             ; 176 us after the response's last stop bit
    mov r0, ticks
    mov osr, r0
    ldi r3, 352 + 28
    jmp spacing
bcast:                                ; no response allowed: the driver stays on
    ldi r3, 352 + 7
    jmp spacing
dub_wait:
    ldi r3, RTO
    wait 0 pin RX timeout r3          ; the discovery response's first start bit
    jmp t, none
    in r3, 16
    in null, 16
    push noblock                      ; the ticks that were left
    ldi r1, 0
    ldi r3, 7                         ; 7 preamble slots at most
    ldi r0, 7                 [2]
    call rxb                          ; the first slot's data bits
dub_pre:
    cmp r0, 0xAA
    jmp z, dub_uid0
    cmp r0, 0xFE
    jmp !z, dub_bad
    call rx_slot
    jmp r3--, dub_pre
dub_bad:
    or r2, F_FMT
    jmp fin
dub_uid0:
    ldi r3, 11
dub_uid:
    call rx_slot                      ; the 12 slots of the encoded UID
    add r1, r0
    jmp r3--, dub_uid
    call rx_slot                      ; checksum high | AA
    mov r3, r0
    call rx_slot                      ; checksum high | 55
    and r0, r3
    shl r0, 8
    sub r1, r0
    call rx_slot                      ; checksum low | AA
    mov r3, r0
    call rx_slot                      ; checksum low | 55
    and r0, r3
    sub r1, r0
    jmp !r1, fin
    or r2, F_CS
    jmp fin
bad_break:
    or r2, F_BREAK
    jmp fin
cut:                                  ; no slot for 2.1 ms inside a response
    or r2, F_SHORT
    jmp fin
none:
    or r2, F_NONE
fin:                                  ; 3.0 ms after our packet; 5.8 ms after a discovery request
    ldi r3, 6000 + 7
    mov r0, r2
    and r0, 1
    jmp !r0, spacing
    ldi r3, 11600 + 7
spacing:
    mov r0, ticks
    mov r1, osr
    sub r0, r1
    cmp r0, r3
    jmp c, spacing
    ldi r0, 0x8000
    or r2, r0
    mov isr, null
    in r2, 16                         ; the end word: flags in [31:16]
    push block
    jmp top
; ---------------------------------------------------------------- subroutines
tx_slot:                              ; OSR[7:0]: start bit, 8 data bits, 2 stop bits
    pin TX, lo                [TB - 2]
    ldi r0, 7
txb:
    out pins, 1               [TB - 2]
    jmp r0--, txb
    pin TX, hi                [7]     ; with ret and the caller's 7 ticks: 16 ticks of stop
    ret
rx_slot:                              ; r0 = the next slot, pushed to the host too
    ldi r0, IST
    wait 0 pin RX timeout r0          ; its start bit
    jmp t, cut
    ldi r0, 7                 [1]
    jmp !pin RX, rx_start             ; the start bit's middle
    or r2, F_FRAME
rx_start:
    nop                       [5]
rxb:
    in pins, 1                [TB - 2]  ; a data bit at its middle
    jmp r0--, rxb
    jmp pin RX, rx_stop               ; the first stop bit
    or r2, F_FRAME
rx_stop:
    in null, 24
    mov r0, isr
    jmp rxf, rx_ovf
    push noblock
    ret
rx_ovf:
    or r2, F_OVF
    ret
