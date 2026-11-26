; nRF24L01+ SPI framing: any command of the chip's command set as one CSN
; frame, with the CE pin and the IRQ pin handled beside it. One core, 71
; words. The radio is the external part: this is its digital interface only.
; nRF24L01+ Product Specification v1.0 (Nordic Semiconductor, September
; 2008): 8.3.1 and Table 20 (commands; STATUS is shifted out on MISO while the
; command byte goes in; data bytes LSByte first, MSBit first in each byte),
; 8.3.2 and Table 22 (SPI timing, Cload 5 pF), 6.1.7 Table 16 (Thce,
; Tpece2csn), 8.5 (IRQ, active low), 9.1 (STATUS: bit 7 reads 0).
;
; Pins: CSN and CE (defines; output pads, PIN instructions), SCK = the
; side-set pin, MOSI = OUT_BASE (OUT_COUNT 1), MISO = IN_BASE (an input pad),
; IRQ (define; an input pad). Before starting the core the host writes PIN_OUT
; with CSN high and the rest low (after reset every pad is 0: CSN low).
; Tick: 41.7 ns (CLKDIV 2 at 48 MHz). In ticks:
;   SCK low 3 (125 ns; Tcl >= 40 ns), high 2 (83 ns; Tch >= 40 ns): 4.8 MHz
;   (Fsck <= 10 MHz at 5 pF, 8 MHz at 10 pF).
;   MOSI changes with the SCK fall: 125 ns before the rise (Tdc >= 2 ns) and
;   held 83 ns after it (Tdh >= 2 ns).
;   MISO is read by the instruction that raises SCK: the level 83 ns after the
;   fall's pad edge (6 clocks less the synchroniser's 2; Tcd <= 55 ns).
;   CSN low to the first SCK rise 6 ticks (250 ns; Tcc >= 2 ns); last SCK
;   fall to CSN high 2 ticks or more (83 ns; Tcch >= 2 ns); CSN high between
;   frames 14 ticks or more (583 ns; Tcwh >= 50 ns).
;   CE: a pulse is 260 ticks (10.83 us; Thce >= 10 us); after CE rises the
;   next CSN fall is at least as far away (Tpece2csn >= 4 us).
;
; Host protocol. TX FIFO, one op word per command:
;   [31] WAIT_IRQ  wait for IRQ low before the command; give up after
;                  (ITO + 1) * 65536 ticks (2.73 ms each). Not with written
;                  data bytes: use it with RD or n = 0.
;   [30] RD        the n data bytes are read (MOSI sends 0x00) and returned
;   [25:24] CE     1: pulse CE after the command; 2: raise CE after the
;                  command and leave it high; 3: lower CE before the command
;   [21:16] n      data bytes after the command byte, 0..32
;   [15:8] the command byte (Table 20)
;   Without RD, ceil(n / 4) words follow: the bytes to write, first byte in
;   [31:24], the last word left-aligned.
; RX FIFO, per op word: one status word (pushed after CSN has risen when
; nothing is read, so that it also says the command is done; before the data
; words of a read), [7:0] = STATUS as shifted out during the command byte, [8] = no device (STATUS bit 7 read as 1, which the chip
; never sends: a pulled-up or stuck MISO), [9] = IRQ did not fall in time and
; the command was not sent (then [7:0] = 0 and no data words follow). With RD,
; ceil(n / 4) words follow: the bytes read, first byte in [31:24], the last
; word left-aligned.
; If the RX FIFO is full the core waits with CSN low and SCK low; the nRF24's
; SPI is static, so the frame resumes when the host reads. A command with no
; SPI purpose (only CE or WAIT_IRQ) is sent as NOP (0xFF), which also returns
; STATUS.
;
; Limits: this is framing. The firmware does not know the register map, does
; not sequence a transmission (the host queues the op words for it: write
; payload with CE pulse, NOP with WAIT_IRQ, write STATUS to clear the flag),
; and does not retry. One radio per core.
.program nrf24_spi
.side_set 1 opt
.shift_out left
.shift_in left
.wrap_target
top:
    pull block
    out r1, 8                         ; flags
    out r3, 8                         ; n
    mov r2, r1
    and r2, 3
    cmp r2, 3
    jmp !z, ce_kept
    pin CE, lo                        ; CE mode 3: low before the command
ce_kept:
    mov r2, r1
    and r2, 0x80
    jmp z, go
    ldi r2, ITO                       ; WAIT_IRQ
irqw:
    ldi r0, 0xFFFF
    wait 0 pin IRQ timeout r0
    jmp t, irq_more
    jmp go
irq_more:
    jmp r2--, irqw
    ldi r2, 0x200                     ; IRQ never fell: nothing is sent
    mov isr, r2
    push block
    jmp top
go:
    pin CSN, lo
    call xfer                         ; the command byte out, STATUS in
    mov r2, isr
    mov r0, r2
    and r0, 0x80
    jmp z, st_ok
    or r2, 0x100                      ; bit 7 of STATUS is never 1
st_ok:
    out null, 8                       ; OSR empty: data words, or zeros for a read
    mov r0, r1
    and r0, 0x40
    jmp !z, rd
    jmp !r3, wdone                    ; no data bytes
    sub r3, 1
wr:
    pull ifempty block                ; 4 more bytes to write
    call xfer
    jmp r3--, wr
wdone:
    pin CSN, hi                       ; the command takes effect
    mov isr, r2
    push block                        ; the status word
    jmp ce
rd:
    mov isr, r2
    push block                        ; the status word, then the data
    jmp !r3, done
    mov r2, r3                        ; n, for the padding
    sub r3, 1
rdl:
    push iffull block                 ; 4 bytes read: a word
    call xfer
    jmp r3--, rdl
pad:
    and r2, 3
    jmp z, done
    in null, 8                        ; left-align the last word
    add r2, 1
    jmp pad
done:
    pin CSN, hi
    push iffull block                 ; the last data word, after the frame
ce:
    and r1, 3                         ; CE mode
    jmp z, top
    cmp r1, 3
    jmp z, top
    pin CE, hi                        ; modes 1 and 2
    ldi r0, 3
hold:
    jmp r0--, hold            [63]    ; 256 ticks: Thce, and Tpece2csn for mode 2
    sub r1, 1
    jmp !z, top                       ; mode 2: CE stays high
    pin CE, lo                        ; mode 1: the pulse ends
.wrap
xfer:                                 ; OSR[31:24] out on MOSI, 8 bits of MISO into the ISR
    ldi r0, 7
xbit:
    out pins, 1       side 0  [2]     ; MOSI, SCK low
    in pins, 1        side 1          ; read MISO, SCK rises
    jmp r0--, xbit
    ret               side 0          ; SCK falls after the last bit
