; 10BASE-T transmitter in firmware for the 48 MHz clock: Manchester on a
; TD+/TD- pair, TP_IDL and link pulses, without the line unit, on any core.
; Config: CLKDIV = 1, side-set pins TD+ and TD- (side 1 = TD+ high, side 2 =
; TD- high, side 0 = idle), define F_GO.
;
; At 48 MHz a bit is 4.8 clocks and a half bit 2.4. The two half bits of a bit
; take (2,3), (2,3), (2,2), (3,2) or (3,2) clocks by the bit's position in a
; group of five: 24 clocks per five bits, the exact mean rate, and every edge
; on the clock nearest to its ideal time, at most 8.33 ns (0.4 clock) from
; it. A half bit is 41.7 or 62.5 ns where 802.3 has 50. docs/eth10-48.md
; compares that with the standard's jitter figures; no real receiver has
; seen it.
;
; Host protocol (FIFO join: 16 words of TX buffering), as eth10_tx except
; that the host supplies the preamble and SFD too:
;   1. write R0 = number of bits - 1 (preamble, SFD, DA .. FCS: 8 * bytes - 1);
;   2. push the bytes little-endian, 4 per word: 0x55 seven times, 0xD5, frame;
;   3. set flag F_GO. The core clears it when the line is idle again.
; The line takes a word every 153.6 clocks; a host that falls behind stalls
; the half bit in progress (an underrun).
;
; One block of four instructions per bit value and phase: check for the last
; bit, count, fetch the next bit, branch. The branch stays in the same bit
; value at the next phase, or falls through to the other value. The ten
; blocks form one ring, closed by the wrap.
.program eth10_48_tx
.side_set 2
.shift_out right autopull 32
.fifo join_tx
idle:
    nop                       side 1 [4]    ; link pulse: 104 ns
    ldi r1, 11999             side 0
idle_wait:                                  ; 12000 x 64 clocks = 16 ms
    jmp f F_GO, frame         side 0 [31]
    jmp r1--, idle_wait       side 0 [31]
    jmp idle                  side 0
frame:
    out r3, 1                 side 0
    jmp !r3, zero0            side 0
    jmp one0                  side 0

.wrap_target
zero0:
    jmp !r0, zero_last_23     side 1
    sub r0, 1                 side 1
    out r3, 1                 side 2 [1]
    jmp !r3, zero1            side 2
one1:
    jmp !r0, one_last_23      side 2
    sub r0, 1                 side 2
    out r3, 1                 side 1 [1]
    jmp r3, one2              side 1
zero2:
    jmp !r0, zero_last_22     side 1
    sub r0, 1                 side 1
    out r3, 1                 side 2
    jmp !r3, zero3            side 2
one3:
    jmp !r0, one_last_32      side 2
    sub r0, 1                 side 2 [1]
    out r3, 1                 side 1
    jmp r3, one4              side 1
zero4:
    jmp !r0, zero_last_32     side 1
    sub r0, 1                 side 1 [1]
    out r3, 1                 side 2
    jmp !r3, zero0            side 2
one0:
    jmp !r0, one_last_23      side 2
    sub r0, 1                 side 2
    out r3, 1                 side 1 [1]
    jmp r3, one1              side 1
zero1:
    jmp !r0, zero_last_23     side 1
    sub r0, 1                 side 1
    out r3, 1                 side 2 [1]
    jmp !r3, zero2            side 2
one2:
    jmp !r0, one_last_22      side 2
    sub r0, 1                 side 2
    out r3, 1                 side 1
    jmp r3, one3              side 1
zero3:
    jmp !r0, zero_last_32     side 1
    sub r0, 1                 side 1 [1]
    out r3, 1                 side 2
    jmp !r3, zero4            side 2
one4:
    jmp !r0, one_last_32      side 2
    sub r0, 1                 side 2 [1]
    out r3, 1                 side 1
    jmp r3, one0              side 1
.wrap

zero_last_23:
    nop                       side 1
    jmp tp_idl                side 2 [2]
zero_last_22:
    nop                       side 1
    jmp tp_idl                side 2 [1]
zero_last_32:
    nop                       side 1 [1]
    jmp tp_idl                side 2 [1]
one_last_23:
    nop                       side 2
    jmp tp_idl                side 1 [2]
one_last_22:
    nop                       side 2
    jmp tp_idl                side 1 [1]
one_last_32:
    nop                       side 2 [1]
    jmp tp_idl                side 1 [1]
tp_idl:
    nop                       side 1 [12]   ; TP_IDL: 13 clocks beyond the last bit (271 ns after a
                                            ; final 0, 312 or 333 ns after a final 1)
    flag clr F_GO             side 0
    jmp !osre, flush          side 0        ; drop the rest of a part-used word
    jmp idle_wait             side 0
flush:
    out null, 32              side 0
    jmp idle_wait             side 0
