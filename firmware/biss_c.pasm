; BiSS-C master, point to point, single-cycle data: blind test round 2,
; firmware only on the frozen chip (docs/blind2/biss-c.md).
; BiSS C Protocol Description rev. D2 (biss-interface.com): MA and SLO idle
; high; the slave latches on MA's first rising edge, pulls SLO low on the
; second (ACK), then sends one bit per rising edge: START (1), CDS, the data
; most significant bit first, nE, nW (both active low), a 6-bit CRC
; (x^6 + x + 1, start 0, sent inverted) over data, nE and nW. When MA stops
; the slave holds SLO low for the BiSS timeout and then releases it. The MA
; level during the timeout is the inverted CDM bit.
;
; Two programs on two cores, because one core cannot both keep MA toggling
; and wait for an edge on SLO at clock resolution:
;   biss_ma (any core but 0 here): MA on its side-set pin, H ticks low and H
;     high per clock while flag GO is set; idle high. With flag CDM set it
;     then holds MA low until biss_c clears the flag (CDM = 1).
;   biss_c (core 0, it needs the host FIFOs): starts MA, waits for ACK and
;     for the START bit's rising edge, and samples every later bit P = 2 H
;     ticks apart from 1.5 P after that edge. So the sample point follows the
;     data as it arrives, whatever the line delay (the specification's line
;     delay compensation), to one clock; MA runs until the last bit has been
;     read, which is more clocks than the frame needs when the delay is long
;     (a point-to-point slave sends zeros for them).
; Both cores use the same CLKDIV. At CLKDIV 1 and 48 MHz, H = 3 is 8 MHz MA,
; H = 24 is 1 MHz; H <= 127 (187.5 kHz at CLKDIV 1, slower with a divider).
;
; Pins: MA = biss_ma's side-set pin (the host gives the pin to that core:
; PIN_OWNER, and sets it high in PIN_OUT before starting); SLO = an input
; (IN_BASE = SLO). CRCCTRL of core 0: POLY 0x03, width 6, IN_TAP.
; Defines: SLO, H, GO and CDM (flag numbers), TRDY, TACK, TBUSY, TOUT (ticks
; each wait may take before the cycle is given up).
;
; Host protocol. TX FIFO, one word per cycle: [7:0] the number of bits after
; CDS minus 2 (data bits + 6), [8] CDM. RX FIFO:
;   header:  [15:0] 0 = a frame follows; 1 = SLO not high within TRDY (the
;            slave is still in its timeout, or the line is stuck low); 2 = no
;            ACK within TACK; 3 = no START within TBUSY. After 1..3 nothing
;            follows. [31:16] (codes 0 and 3) TACK minus the ticks from GO to ACK.
;   data:    the bits after CDS (data, nE, nW, CRC as received), first bit
;            highest: a word per 32 bits, then a word with the bits left over
;            in its low end (always present, possibly no bits).
;   trailer: [0] CRC good, [1] CDS, [2] SLO never rose again within TOUT,
;            [31:16] TOUT minus the ticks from the last bit to SLO's rise.
; The host must take a cycle's words before asking for the next cycle.
; test/model/biss_c_device.py has the host side (cycle_word, Cycle).
.program biss_c
.shift_out right
.shift_in left autopush 32
.in_pins SLO
.define P 2 * H
.define RESIDUE 0x02                  ; the CRC register after data, nE, nW and the inverted CRC
top:
    pull block
    out r0, 8                         ; bits after CDS, minus 2
    out r1, 1                         ; CDM
    jmp !r1, cdm0
    flag set CDM
cdm0:
    ldi r1, 1
    ldi r3, TRDY
    wait 1 pin SLO timeout r3         ; the slave is ready when SLO is high
    jmp t, fail
    ldi r2, TACK
    ldi r3, TBUSY
    flag set GO                       ; MA starts
    wait fall SLO timeout r2          ; ACK
    jmp t, no_ack
    wait rise SLO timeout r3          ; the START bit's edge, to the clock
    jmp t, no_start
    in r2, 16                         ; header: code 0 ...
    in null, 16                       ; ... (autopush)
    mov crc, null             [3 * H - 5]
    mov r1, pins              [P - 1] ; CDS, 1.5 bits after the edge (not in the CRC)
bit:
    in pins, 1                        ; a bit, in its middle (feeds the CRC)
    jmp r0--, bit             [P - 2]
    in pins, 1                        ; the last CRC bit
    flag clr GO                       ; MA stops after the clock in progress
    ldi r3, TOUT
    wait rise SLO timeout r3          ; the end of the slave's timeout
    flag clr CDM                      ; MA high again
    push block                        ; the bits left over
    and r1, 1
    shl r1, 1                         ; CDS
    mov r2, crc
    cmp r2, RESIDUE
    jmp !z, crc_bad
    or r1, 1
crc_bad:
    jmp !t, done
    or r1, 4                          ; SLO stuck low
done:
    in r3, 16
    in r1, 16                         ; the trailer (autopush)
    jmp top
no_start:
    ldi r1, 3
    jmp fail
no_ack:
    ldi r1, 2
fail:
    flag clr GO
    flag clr CDM
    in r2, 16
    in r1, 16                         ; header with the code (autopush)
    jmp top

.program biss_ma
.side_set 1
.wrap_target
idle:
    wait 1 flag GO          side 1    ; idle: MA high
clock:
    nop                     side 0 [H - 1]
    jmp f GO, clock         side 1 [H - 1]
    jmp !f CDM, idle        side 1
    wait 0 flag CDM         side 0    ; CDM = 1: MA low through the slave's timeout
.wrap
