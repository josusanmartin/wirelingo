; TM1637 LED driver and key scan, host side (blind test round 2,
; docs/blind2/tm1637.md). Titan Micro TM1637 datasheet V2.4: a two-wire bus
; that looks like I2C but has no address, sends each byte least significant
; bit first, and answers every byte with an ACK (DIO low during a 9th clock).
;
; Pins (defines): CLK and DIO, both uio pads in open-drain mode (the host
; sets OD_MASK and writes 1 to both in PIN_OUT; pull-ups to the display's
; supply are external, 10 k on the datasheet's circuit). OUT_BASE = DIO
; (count 1), IN_BASE = DIO. A written 1 releases the line, 0 pulls it low.
;
; Tick: 1 us (CLKDIV 48 at 48 MHz, exact). Writing: CLK high 5 us, low 6 us
; (90.9 kHz; datasheet: at most 500 kHz, pulse width at least 400 ns), DIO
; set 3 us before CLK rises (setup at least 100 ns; the 3 us also cover the
; pull-up's rise) and held while CLK is high. Reading the key byte: CLK high
; 5 us, low 5 us (100 kHz; datasheet: below 250 kHz), DIO sampled 4 us after
; CLK rises. A late host stretches CLK low between bytes, which the TM1637
; allows (it has no timeout).
;
; Host protocol. TX FIFO: a header word, [7:0] = n, the bytes to write after
; START (1..15, the command first), [8] = 1 to read the key-scan byte after
; them (the command must then be 0x42); then ceil(n / 4) words of bytes, the
; first in [7:0]. One transaction is START, the bytes, [the key byte], STOP.
; RX FIFO: one word per transaction:
;   [7:0]   the key byte as the datasheet's table gives it (first bit received
;           = bit 0; 0xFF = no key), 0 when none was read
;   [8]     a written byte was not acknowledged: the rest were not sent
;   [9]     no ACK after the key byte
;   [10]    CLK or DIO was low before START (stuck bus): nothing was sent
;   [15:12] the number of bytes acknowledged
; In every case the transaction ends with a STOP and the FIFO words of the
; transaction are consumed, so the next header is read as a header.
;
; r0 = bit counter, r1 = bytes left, r2 = status, r3 = read flag.
.program tm1637
.clkdiv 48
.shift_out right
.shift_in right
.out_pins DIO 1
.in_pins DIO
top:
    pull block                        ; the header
    out r1, 8                         ; n
    out r3, 1                         ; read the key byte?
    out null, 23                      ; OSR empty: the byte words follow
    jmp !r1, top                      ; n = 0: nothing to do
    ldi r2, 0
    jmp !pin CLK, stuck               ; both lines must be high (idle)
    jmp pin DIO, start
stuck:
    or r2, 4
    jmp drop
start:
    pin DIO, lo               [4]     ; START: DIO falls while CLK is high
    pin CLK, lo               [1]
byte:
    pull ifempty block                ; the next 4 bytes
    ldi r0, 7
wbit:
    out pins, 1               [2]     ; a data bit, least significant first
    pin CLK, hi               [4]     ; the TM1637 takes it on this rise
    pin CLK, lo               [1]
    jmp r0--, wbit
    pin DIO, hi               [2]     ; release DIO: the TM1637 holds it low (ACK)
    pin CLK, hi               [3]     ; the 9th clock
    jmp pin DIO, nack                 ; sampled 4 us after the rise
    pin CLK, lo               [2]     ; the TM1637 releases DIO after this fall
    add r2, 16                        ; one more byte acknowledged
    sub r1, 1
    jmp r1, byte
    jmp !r3, stop
    ldi r0, 7                         ; the key byte: the TM1637 changes DIO on CLK's falls
rbit:
    pin CLK, hi               [3]
    in pins, 1                        ; sampled 4 us after the rise, first bit = bit 0
    pin CLK, lo               [3]
    jmp r0--, rbit
    pin CLK, hi               [3]     ; the 9th clock: the TM1637 pulls DIO low again
    jmp !pin DIO, rack
    or r2, 2                          ; no ACK after the key byte
rack:
    pin CLK, lo               [2]
stop:
    pin DIO, lo               [2]     ; (CLK is low)
    pin CLK, hi               [4]
    pin DIO, hi               [4]     ; STOP: DIO rises while CLK is high
    in r2, 8                          ; status above the key byte
    in null, 16                       ; right-align: key [7:0], status [15:8]
    push block
    jmp top
nack:
    pin CLK, lo               [2]
    or r2, 1
    sub r1, 1                         ; the byte just sent is gone from the OSR
    jmp !r1, stop
drop:                                 ; take the bytes that will not be sent
    pull ifempty block
    out null, 8
    sub r1, 1
    jmp r1, drop
    jmp stop
