; Autonomous USB device, low or full speed, with an interrupt IN endpoint 1
; (v0.3 ISA, docs/isa.md): usb_enum plus endpoint 1, which reports pins. Each
; IN to endpoint 1, once configured, gets a 2-byte DATA0/DATA1 packet:
; [0] = P16-P23 (ui[4:0]) and [1] = P24-P31 (V0-V7, for example written by
; core 1). 256 of the bank's 256 words, descriptor tables included; the table
; reads, CMPW, `jmp !t` and `flag tog` make the room.
;
; Retries: a report is sampled once, when the first IN for it arrives, and
; held until the host ACKs it. A retry after a lost ACK resends the same bytes
; with the same DATA toggle, even if the inputs changed and even after EP0
; transfers in between. The ACK clears the report and flips the toggle.
; SET_CONFIGURATION empties the report and resets the toggle to DATA0. A bus
; reset deconfigures the device, so endpoint 1 is silent until the next
; SET_CONFIGURATION (docs/usb-enumeration.md#interrupt-in-retry-behavior).
;
; One core (core 0) with the line unit doing NRZI, bit stuffing, bit timing and
; the EOP; pe.usbenum.load_writes() is the whole host side.
; Defines (pe.usbenum): DP = the line unit's TXP/RXP pin, DM = the next pin, so
; "DM high" is J at either speed: low speed has D+ on DP and the 1.5k pull-up
; on D-; full speed has D- on DP and the pull-up on D+. TURN = the delay before
; a response: 63 at low speed (32 clocks per bit), 4 at full speed (4).
; Line unit: LINECFG = 0x49F3 (EN | NRZI | STUFF_K 6 | STUFF_ONES | DIFF |
;   END 1 (SE0, then J) | END_BITS 2 | RX_EN); LINEDIV = 32 << 16 | 32 << 8
;   (low speed) or 4 << 16 | 4 << 8 (full speed) at 48 MHz, CLKDIV 1.
; CRCCTRL: poly 0x8005, 16 bits, IN_TAP and OUT_TAP: received DATA is read bit
;   by bit through the CRC (residue 0x800D), and transmitted payload is sent
;   bit by bit through it.
; SHIFTCTRL: both right, no autopush or autopull.
;
; Persistent state:
;   r3  token filter: the 16 bits after a token's PID (address, endpoint 0,
;       CRC5) as `mov r, ::isr` shows them; endpoint 1's is r3 XOR EP1_K.
;   r2  control transfer: [7:0] = the descriptor table word of the next packet,
;       [8] = its DATA toggle (0: DATA1), [15:10] = bytes left. With F_ADDR:
;       the address SET_ADDRESS gave, then its filter, until the status stage.
;   r1  the complement of the outstanding EP1 report, or zero when there is
;       none. Report bits 7:5 are zero on the chip, so a held report is never
;       zero. ISR keeps it while an EP0 IN reuses r1 as the table pointer.
;   LR  the SETUP continuation, chosen while wLength and the CRC arrive and
;       taken (`ret`) only after both pass.
;   F_STALL, F_ADDR, F_SENT (our EP0 DATA awaits the host's ACK), F_EXP and
;   F_SETUP (DATA expected after an OUT or SETUP to us), F_CFG (configured),
;   F_T1 (endpoint 1's toggle), F_SENT1 (our EP1 DATA awaits the ACK).
; r0 is scratch. Our own packets come back through the receiver and are
; dropped (`echo`).
;
; Timing check: test/model/usb_ep1_timing.py (test_usb_enum_ep1.py -k
; deadlines). A SETUP continuation is a CALL whose return is abandoned at
; `idle` when the request is rejected or a bus reset comes. The stock checker's
; CALL/RET scan (python -m pe.timing) follows that abandoned path across `idle`
; to the next SETUP and counts its fresh CALL as a nested one that overwrote
; LR, so it fails here. The test-local check starts a fresh link at `idle` and
; follows each live continuation with the flags tracked exactly, which assumes
; core 0 is the sole writer of F0-F7 while this runs (no other core and no
; host write FSET or FCLR; reading them is fine).
.program usb_enum_ep1
.origin 0                          ; descriptors live in core 0's bank
.shift_in right
.in_pins 16                         ; low half of PINS is the report
.shift_out right
.define F_STALL 0
.define F_ADDR 1
.define F_SENT 2
.define F_EXP 3
.define F_SETUP 4
.define F_CFG 5
.define F_T1 6                    ; endpoint 1's DATA toggle (0: DATA0)
.define F_SENT1 7                 ; our endpoint-1 DATA awaits the host's ACK
.define EP1_K 0x10D               ; token tail XOR between endpoint 0 and 1 at any address
.define FILTER0 0x0008             ; token filter of address 0, endpoint 0
; Before each response the J that ends the host's EOP is awaited with a timeout
; (2.5 us of SE0 there is a bus reset). At full speed the J is already there
; when that WAIT is reached, so the instructions before it count toward the
; turnaround; at low speed (TURN 63) the 2-bit EOP outlasts them and the WAIT
; waits. J_LATE tells the turnaround delays which, so the answer goes out on
; the same clock as before at either speed (docs/fault-testing.md, finding 6).
.define J_LATE (TURN > 8)
.define CRC5_K 0x08                ; constant term of the software CRC5 (`addr_filter`)
    jmp reset
se0:
    jmp pin DP, idle
; ---------------------------------------------------------------- bus reset, idle
reset:                             ; power-up and bus reset: the default address
    ldi r3, FILTER0
    flag clr F_ADDR
    flag clr F_CFG
    flag clr F_STALL
    ldi r1, 0                      ; no report (no observable effect: endpoint 1
                                   ; is off until SET_CONFIGURATION empties it)
    ldi r2, dev                    ; no transfer
    wait 1 pin DM                  ; J
idle:
    ldi r0, 120                    ; 2.5 us of SE0 is a bus reset
    wait 1 pin DM timeout r0
    jmp t, se0
    wait 0 pin DM                  ; a packet (any K in its SYNC will do: the
    jmp !pin DP, idle              ; line unit queues from its first edge), or SE0
                                   ; (a level: `wait fall` missed an SE0 that began
                                   ; within 2 clocks before it, i.e. a bus reset)
    in line, 16                    ; SYNC + PID
    jmp t, idle
    mov r0, ::isr                  ; 0x100 | rev8(PID) when the SYNC is right
    cmp r0, 0x14B                  ; ACK
    jmp z, got_ack
    cmp r0, 0x1C3                  ; DATA0
    jmp z, got_data0
    cmp r0, 0x1D2                  ; DATA1
    jmp z, got_data1
; ---------------------------------------------------------------- tokens
    flag clr F_SENT                ; the host's ACK must follow our DATA directly
    flag clr F_SENT1
    flag clr F_SETUP
    flag clr F_EXP
    in line, 16                    ; address, endpoint, CRC5 (or a SOF's frame)
    jmp t, idle                    ; too short
    in line, 1                     ; the frame must end here
    jmp !t, skip                   ; v0.3: `jmp !t`
tok_end:
    mov r0, ::isr                  ; the tail as the filter holds it
    cmp r0, r3
    jmp z, ours
    jmp !f F_ADDR, other           ; another address or endpoint, a SOF, a bad CRC5
    cmp r0, r2                     ; the new address, before we saw the ACK of
    jmp !z, idle                   ; SET_ADDRESS's status stage (it was lost):
commit:
    mov r3, r2
    flag clr F_ADDR
    ldi r2, dev
    jmp f F_SENT, clear_sent
ours:
    mov r0, isr
    cmp r0, 0x6980
    jmp z, got_in
not_in:
    cmp r0, 0xE180
    jmp z, expect
    cmp r0, 0x2D80
    jmp !z, idle
got_setup:
    flag set F_SETUP
    flag clr F_ADDR
expect:
    flag set F_EXP
    jmp idle
other:                             ; endpoint 1 at our address?
    xor r0, EP1_K
    cmp r0, r3
    jmp !z, idle
    jmp !f F_CFG, idle             ; it exists once configured
    mov r0, isr
    cmp r0, 0x6980
    jmp !z, idle
ep1_in:
    flag set F_SENT1               ; got_in's turnaround, then back to ep1_data
got_in:                            ; (no untimed WAIT here: a bus reset that
    ldi r0, 120                    ; runs on from the token's EOP must get out)
    wait 1 pin DM timeout r0       ; the host's EOP is over (J), or a bus reset:
    jmp t, se0                     ; SE0 (or K) for 121 ticks, no answer
    ldi r0, 0x80
    mov osr, r0 [TURN - 3 + J_LATE]
in_sync:
    out line, 8                    ; queue SYNC while choosing the PID
    jmp f F_SENT1, ep1_pid
    jmp f F_STALL, stall_pid
    jmp f F_ADDR, data1_pid
    mov r0, r2
    and r0, 0x100
    jmp z, data1_pid
data0_pid:
    ldi r0, 0xC3
    jmp send_pid
ep1_pid:
    jmp !f F_T1, data0_pid
data1_pid:
    ldi r0, 0x4B
send_pid:
    mov osr, r0
    out line, 8
    jmp f F_SENT1, ep1_data        ; endpoint 1's DATA (F_SENT1 is set only there)
    jmp f F_STALL, echo
    flag set F_SENT
    mov isr, r1                    ; save the report across EP0 DATA
    mov crc, ~null                 ; CRC16 over the payload
    jmp f F_ADDR, finish          ; SET_ADDRESS's status stage: no data
    jmp packet_len                 ; F_SENT selects the IN continuation
in_n:
    jmp !r0, finish                ; zero-length packet
    shl r0, 3
    sub r0, 1                      ; payload bits - 1
    mov r1, r2                     ; reuse r1 after saving the report in ISR
s_word:
    mov osr, [r1]                  ; v0.3 table read: the next 4 bytes (one more clock)
    add r1, 1
s_bit:                             ; through the CRC, LSB first
    out line, 1
    jmp r0--, s_more
    jmp finish                     ; the packet's last bit
s_more:
    jmp !osre, s_bit
    jmp s_word
finish:                            ; the CRC16, inverted, MSB first
    mov r1, ~crc
    mov osr, ::r1
    out null, 16
    out line, 16
    jmp f F_ADDR, addr_filter
restore:
    mov r1, isr                    ; recover the report before reading echo
; ---------------------------------------------------------------- packet ends
echo:                              ; our own packet comes back: drop it. First,
    ldi r0, 120 [2]
    jmp pin DP, skip               ; the first K has already arrived
    wait 1 pin DM timeout r0
    jmp t, se0                     ; SE0 for 2.5 us hid our own packet: a reset
skip:                              ; or the rest of one we don't want
    in line, 16
    jmp t, idle
    jmp skip
; ---------------------------------------------------------------- endpoint 1
stall_pid:
    ldi r0, 0x1E
    jmp send_pid
ep1_data:
    mov crc, ~null
    jmp r1, cached
    mov r1, ~pins                  ; complement: a captured report is never zero
cached:
    mov osr, ~r1
    mov isr, r1
    ldi r0, 15
    jmp s_bit
; ---------------------------------------------------------------- ACK
got_ack:
    mov isr, ~null
    in line, 4
    jmp !t, skip
    mov r0, ::isr
    cmp r0, 0xFFFF                 ; unread and received dribble bits are all ones
    jmp !z, idle
ack_end:
    jmp f F_SENT1, ack1
    jmp !f F_SENT, idle            ; not for our DATA
    jmp f F_ADDR, commit
    flag clr F_SENT
    jmp packet_len                 ; F_SENT is clear: advance after sizing
ack1:                              ; endpoint 1's packet went through
    flag clr F_SENT1
    flag tog F_T1                  ; v0.3: the other DATA toggle
    ldi r1, 0                     ; clear the accepted report
    jmp idle
clear_sent:
    flag clr F_SENT
    jmp idle
packet_len:                        ; r0 = min(8, bytes left)
    mov r0, r2
    shr r0, 10
    cmp r0, 8
    jmp c, pl_ret
    ldi r0, 8
pl_ret:
    jmp f F_SENT, in_n             ; IN payload length returned in r0
    shl r0, 10
    sub r2, r0                     ; bytes left - n
    add r2, 2                      ; the next packet's word
    xor r2, 0x100                  ; and the other DATA toggle
    jmp idle
addr_filter:                       ; r2 |= the CRC5 of (address, endpoint 0):
    mov r0, r2                     ; long division of the 11 bits, first bit
    shr r0, 3                      ; at bit 12 (13-bit ALU immediates); the
    and r0, 0x1FC0                 ; mask drops a CRC already there (a retry)
    ldi r1, 10
c5_bit:
    cmp r0, 0x1000
    jmp c, c5_next                 ; bit 12 clear
    xor r0, 0x1280                 ; x^5 + x^2 + 1 at bits 12, 9, 7
c5_next:
    shl r0, 1
    jmp r1--, c5_bit
    shr r0, 8                      ; the remainder was at bits 12..8
    xor r0, CRC5_K                 ; the 0x1F preset and final inversion
    or r2, r0
    jmp restore
; ---------------------------------------------------------------- DATA
got_data1:
    jmp f F_SETUP, skip            ; a SETUP's data stage is DATA0
got_data0:
    jmp !f F_EXP, skip
    flag clr F_EXP
    mov crc, ~null                 ; CRC16 over what follows the PID
    ldi r0, 31
    jmp !f F_SETUP, d_count
d_cap:                             ; read the first four SETUP bytes through the CRC
    in line, 1
    jmp t, idle
    jmp r0--, d_cap
setup_header:
    mov r0, isr                    ; bRequest and bmRequestType
    mov r2, ::isr                  ; reversed wValue
    ; Choose the return address while wLength and CRC are still arriving.
    ; The continuation runs after the handshake, never on rejection.
    cmp r0, 0x0680
    jmp z, get_desc_start
    cmp r0, 0x0500
    jmp z, set_addr_start
    cmp r0, 0x0900
    jmp z, set_cfg_start
    ldi r2, dev + 1 + (1 << 10)
    cmp r0, 0x0880
    jmp !z, check_status
    jmp !f F_CFG, capture_clamp
    ldi r2, cfg + 1 + (1 << 10)
capture_clamp:
    call d_count
    jmp clamp
check_status:
    ldi r2, dev + 1 + (2 << 10)
    sub r0, 0x80
    cmp r0, 3
    jmp c, capture_clamp
    call d_count
stall:
    flag set F_STALL
    jmp echo
d_count:
    ldi r0, 0                      ; bits from here on
.wrap_target
d_bit:                             ; 3 instructions per bit (full speed: 4 clocks)
    in line, 1                     ; through the CRC tap
    jmp t, d_end
    add r0, 1
.wrap
d_end:                             ; the ISR's low half is the last payload word
    jmp !f F_SETUP, d_crc          ; (a SETUP's wLength)
    cmp r0, 48                     ; 8 bytes + CRC16 in all
    jmp !z, idle
d_crc:
    mov r0, crc                    ; residue 0x800D (v0.3: one 16-bit compare)
    cmp r0, 0x800D
    jmp !z, idle                   ; bad: no handshake, the host retries
    ldi r0, 0xD280
    jmp f F_SETUP, handshake
    jmp !f F_STALL, handshake
    ldi r0, 0x1E80
handshake:
    mov osr, r0
    ldi r0, 120
    wait 1 pin DM timeout r0
    jmp t, se0 [TURN - 2 + 2 * J_LATE]
    out line, 16
    jmp !f F_SETUP, echo
    flag clr F_SETUP
    flag clr F_STALL
    ret                           ; dispatch after good length and CRC
get_desc_start:
    call d_count
get_desc:
    mov r0, r2
    and r0, 0xFF                   ; descriptor type, bit-reversed
    ldi r2, dev + (18 << 10)
    cmp r0, 0x80                   ; 1: device
    jmp z, clamp
    ldi r2, cfg + (25 << 10)
    cmp r0, 0x40                   ; 2: configuration
    jmp !z, stall                  ; strings, qualifier, ...
clamp:
    mov r0, isr                    ; wLength
    cmp r0, 32                    ; both tables are shorter than 32 bytes
    jmp !c, echo
    shl r0, 10
    cmp r0, r2
    jmp !c, echo
    and r2, 0x3FF
    or r2, r0
    jmp echo
set_addr_start:
    call d_count
set_addr:                          ; r2 = the address, bit-reversed (its filter
    flag set F_ADDR                ; is computed while the status stage's
    jmp echo
set_cfg_start:
    call d_count
set_cfg:                           ; validate wValue before changing configuration or toggles
    add r2, r2                     ; Z validates wValue, C is its bit 0
    jmp !z, stall
    ldi r1, 0
    flag clr F_CFG
    flag clr F_T1
    jmp !c, cfg_ok
    flag set F_CFG
cfg_ok:
    ldi r2, dev                    ; status stage: zero-length DATA1
    jmp echo
; ---------------------------------------------------------------- descriptors
; v0.3: a table of 32-bit words read by `mov osr, [r1]` (docs/isa.md §5.2), four
; bytes per word, the first in [7:0] (OUT shifts right, so it goes out first).
; r2's [7:0] is a word address here: a packet (8 bytes) is two words, so every
; transfer starts on a word (dev, cfg, dev+1 for 00 00 / 00, cfg+1 for 01). The
; bytes are pe.usbdev.DEVICE_DESC and CONFIG_DESC (test_usb_autonomous checks).
dev:                               ; device descriptor (18 bytes)
    .data 0x01100112               ; bLength 18, type 1, bcdUSB 1.10
    .data 0x08000000               ; class, subclass (GET_STATUS's 00 00), protocol, bMaxPacketSize0 8
    .data 0x56341209               ; idVendor 0x1209 (pid.codes), idProduct 0x5634
    .data 0x00000001               ; bcdDevice 0.01 (01: GET_CONFIGURATION, configured), iManufacturer, iProduct
    .data 0x00000100               ; iSerialNumber, bNumConfigurations 1 (+2 pad)
cfg:                               ; configuration + interface + endpoint (25 bytes)
    .data 0x00190209               ; bLength 9, type 2, wTotalLength 25
    .data 0x80000101               ; bNumInterfaces 1, bConfigurationValue 1, iConfiguration, bmAttributes
    .data 0x00040932               ; bMaxPower 100 mA; interface: bLength 9, type 4, number 0
    .data 0x00FF0100               ; alternate 0, 1 endpoint, class vendor, subclass 0
    .data 0x05070000               ; protocol 0, iInterface; endpoint: bLength 7, type 5
    .data 0x00080381               ; bEndpointAddress 0x81 (IN 1), interrupt, wMaxPacketSize 8
    .data 0x0000000A               ; bInterval 10 ms (+3 pad)
