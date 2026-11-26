; MicroWire serial EEPROM master, 93Cxx family (93LC46B and relatives): READ
; (with sequential read), EWEN, EWDS, ERASE, WRITE, ERAL, WRAL, and the
; ready/busy poll after every programming instruction. One core.
;
; Pins: CS = any output (define, active high); CLK = the side-set pin;
;   DI (to the EEPROM) = OUT_BASE, OUT_COUNT 1; DO (from the EEPROM) = an
;   input pad (define DO, also IN_BASE). DO is high-Z except during a READ and
;   the status poll: the board gives it a pull-up (see NOBUSY below).
;
; Tick = 250 ns (CLKDIV 12 at 48 MHz, exact). CLK is 2 ticks high and 2 low:
; 1 MHz, the most the 93LC46B's 2.5 V column and a second vendor's 2.7 V column
; (1 MHz, 250 ns high and low) both allow. In ticks: CS high 2 before the first
; CLK rise (tCSS), DI changes as CLK falls (tDIS 2, tDIH 2), DO is read 2 ticks
; after the CLK rise that shifts it out, less the 2 clocks of the input
; synchroniser: 22 clocks = 458 ns after the pad rises at 48 MHz, for a tPD of
; at most 250 ns. CS is low 2 ticks (tCSL 250 ns) before the poll, and DO is
; first looked at 58 clocks = 1208 ns after CS rises (tSV <= 300 ns).
;
; Host protocol. One TX word per instruction, the bits in the order they go on
; the wire from bit 31 down: start bit (1), 2 opcode bits, ABITS address bits
; (define: 6 for the 16-bit 93x46B, 7 for the 8-bit 93x46A; other family
; members have more), then DBITS data bits (define: 16 or 8) for WRITE and
; WRAL. For READ, bits [7:0] are the number of words to read less one
; (sequential read; the bits a READ clocks out end above bit 8 for every
; family member). The firmware decodes the opcode itself, so the host cannot
; leave the poll out:
;   READ  (10):          clocks the header, checks the dummy 0, reads the words.
;   WRITE (01), WRAL:    header + data, CS low (starts the cycle), poll.
;   ERASE (11), ERAL:    header, CS low, poll.
;   EWEN, EWDS:          header, CS low.
; RX: READ gives one word per data word, [DBITS-1:0], and bit DBITS (NODUMMY) set
; in the first if DO was not 0 after the last address bit: no device answered.
; Every other instruction gives one word: 0, or
;   bit 17 TIMEOUT: DO never went high within PN waits of PT + 1 ticks each
;          (defines; 2 * 40001 ticks = 20 ms by default, tWC is at most 6 ms);
;   bit 18 NOBUSY: DO was already high at the first look, so no write cycle
;          was running: the device is write-disabled (no EWEN), or absent.
;
; Limits: the instruction and its data must fit one 32-bit word (3 + ABITS +
; DBITS <= 32, true for the whole family). ERAL and WRAL are specified only for
; VCC >= 4.5 V, so not for a 3.3 V supply. Nothing here drives ORG.
.program microwire_93c
.clkdiv 12
.side_set 1 opt
.shift_out left
.shift_in left
.define HDR 3 + ABITS
.wrap_target
top:
    pull block              side 0
    mov r2, osr                     ; [7:0]: words - 1 for a READ
    mov r0, ::osr                   ; bit 0 = start, 1 = opcode MSB, 2 = opcode LSB,
    shr r0, 1                       ;   3, 4 = the first two address bits
    and r0, 15
    ldi r1, HDR - 1                 ; clocks - 1
    mov r3, r0
    and r3, 3                       ; r3 = what follows the clocks: 1 = read, 2 = poll, 0 = nothing
    cmp r3, 1
    jmp z, send                     ; 10 READ
    jmp !r3, op00
    cmp r3, 3
    jmp z, with_poll                ; 11 ERASE
with_data:                          ; 01 WRITE (and WRAL)
    ldi r1, HDR + DBITS - 1
with_poll:
    ldi r3, 2
    jmp send
op00:
    cmp r0, 8
    jmp z, with_data                ; 00 01 WRAL
    cmp r0, 4
    jmp z, with_poll                ; 00 10 ERAL
send:                               ; 00 11 EWEN and 00 00 EWDS fall here with r3 = 0
    pin CS, hi
bits:
    out pins, 1             side 0 [1]
    jmp r1--, bits          side 1 [1]
    jmp !r3, reply          side 0
    cmp r3, 1
    jmp z, read
; ---- ready/busy poll
    pin CS, lo              [1]     ; the falling edge starts the cycle; tCSL
    pin CS, hi              [3]     ; status within tSV
    ldi r3, 4                       ; NOBUSY
    jmp pin DO, reply
    ldi r1, PN - 1
busy:
    ldi r0, PT
    wait 1 pin DO timeout r0
    ldi r3, 0
    jmp !t, reply
    jmp r1--, busy
    ldi r3, 2                       ; TIMEOUT
reply:
    pin CS, lo
    in r3, 16
    in null, 16                     ; the code in [18:16]
    push block
    jmp top
; ---- read: DO shows the dummy 0, then one bit per CLK rise
read:
    and r2, 0xFF
    ldi r3, 0
    jmp !pin DO, word
    ldi r3, 1                       ; NODUMMY
word:
    in r3, 16                       ; ends above the data: NODUMMY is bit DBITS
    ldi r3, 0
    ldi r1, DBITS - 1
rbit:
    nop                     side 1 [1]
    in pins, 1              side 0
    jmp r1--, rbit
    push block                      ; a full RX FIFO stalls here with CLK low
    jmp r2--, word
    pin CS, lo
.wrap
