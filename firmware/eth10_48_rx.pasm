; 10BASE-T receiver in firmware for the 48 MHz clock (v0.3 ISA), on any core.
; No line unit: the core recovers the bit clock itself, one bit at a time, and
; checks the 802.3 FCS with its CRC tap. docs/eth10-48.md has the measured
; margins; they are smaller than the line unit's (docs/isa.md 4.7) at 50 MHz.
;
; Config: CLKDIV = 1 (one instruction per clock; a bit is 4.8 clocks),
; IN_BASE = RX (the comparator output, idle low, as for eth10_rx),
; CRCCTRL = 0x009F1DB7 and POLY_HI = 0x04C1 (CRC-32, IN_TAP), define RX.
;
; Clock recovery. Every Manchester bit has an edge in its middle. Call D the
; clock in which the core sees that edge. Three clocks later (D+3) the line
; shows the first half of the next bit, whether or not there was an edge at
; the bit boundary: a 1 is low then high, so the level at D+3 is the
; complement of the next bit. `mov r2, pins` takes it. `wait pins != r2` then
; ends in the clock in which the line leaves that level, which is the next
; mid-bit edge (at once, if it already has), and that clock is the next D.
; So the sample point is re-timed on every bit and a frequency offset cannot
; accumulate. A bit takes 4 or 5 clocks: mov, wait (1 or 2), and two more
; instructions, of which one shifts the sampled level into the ISR.
;
; What it needs from the wire, in clocks of 20.83 ns after an edge seen at D:
; an edge at the bit boundary must be visible by D+3 and the next mid-bit edge
; not before D+4. With the nominal 2.4 and 4.8 clocks and the sampling phase
; unknown, that leaves 12.5 ns for a late boundary edge and 16.7 ns for an
; early mid-bit edge, measured edge to edge.
;
; The FCS over complemented bits. The ISR, and so the CRC tap, gets the level
; at D+3: every frame bit complemented. The CRC register is linear, so the
; complement adds the same word to the register after every bit if the preset
; differs by that word: u = 0x03BF0B6D, the register value that a 1 bit maps
; to itself. Preset 0xFFFFFFFF ^ u = 0xFC40F492 (the table word below); a good
; frame, DA .. FCS, ends at 0xC704DD7B ^ u = 0xC4BBD616.
;
; Records, as eth10_rx_fcs: the frame proper (DA .. FCS), 24 bits per word in
; [31:8], the first bit lowest, BITS COMPLEMENTED; the last word (its k bits
; at the top; an empty word if k = 0); then a trailer: count << 16 | 0x80 |
; FCS good ([0]). Only trailers have a non-zero low byte. The host must take
; a word every 24 bit times (2.4 us): a full RX FIFO stalls the bit loop and
; the frame is lost (its record has a bad FCS).
;
; The end of a frame is a line that keeps its level: the wait gives up after
; its tick budget (r1), about 190 ns after the last mid-bit edge, before
; TP_IDL (at least 250 ns high) ends. That check comes before the shift, so
; no bit beyond the frame reaches the CRC or the count.
; r0 = frame bits / 4, r1 = tick budget, r2 = the sample, r3 = scratch.
.program eth10_48_rx
.shift_in right autopush 24
.shift_out right
start:
    ldi r3, crc_preset
    mov osr, [r3]                 ; the CRC preset, kept in the OSR while hunting
hunt:
    wait rise RX                  ; D: the mid-bit edge of a preamble 1 (or noise)
    ldi r1, 6                     ; budget: the SFD's last edge and two bits
    ldi r0, 0
    jmp pin RX, hunt              ; D+3 high: a 0 follows (preamble), or a link pulse
    wait 1 pin RX timeout r1      ; low: a 1 follows a 1, the SFD's last bit
    jmp t, hunt                   ; no edge: it was noise
    mov crc, osr                  ; the frame proper starts with the next bit
.wrap_target
bit0:
    mov r2, pins                  ; D+3: the complement of the next bit
    wait pins != r2 mask 1 timeout r1   ; its mid-bit edge
    jmp t, done                   ; none: the frame ended with the last bit
    in r2, 1                      ; through the CRC tap; autopush every 24
    mov r2, pins
    wait pins != r2 mask 1 timeout r1
    in r2, 1
    ldi r1, 4                     ; two more bits: up to 2 waiting ticks each
    mov r2, pins
    wait pins != r2 mask 1 timeout r1
    add r0, 1                     ; four bits
    in r2, 1
    mov r2, pins
    wait pins != r2 mask 1 timeout r1
    in r2, 1
    ldi r1, 4
.wrap
done:
    mov osr, crc
    push block                    ; the last word
    ldi r2, 0x80                  ; trailer: FCS bad
    out r3, 16
    cmp r3, 0xD616                ; CMPW, the residue's low half
    jmp !z, trailer
    out r3, 16
    cmp r3, 0xC4BB                ; high half
    jmp !z, trailer
    ldi r2, 0x81                  ; FCS good
trailer:
    shl r0, 2                     ; bits
    in r2, 16
    in r0, 16                     ; ISR = count << 16 | status, autopushed
    jmp start
crc_preset:
    .data 0xFC40F492
