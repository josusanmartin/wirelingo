; 1.000 Gbit/s (20-pin Full-Duplex) — Core 2 ui[4:0] RX (250 Mbit/s @ 50 MHz).
; Waits for host GO (F0, keeping RX immune to QSPI pre-staging), then waits for
; in-band SFD (ui[4]=P20 rising on 5b11101) and captures 48 beats (30 bytes) into RXF2!
.program rx250_5bit
.define SFD_PIN 20              ; ui[4]: 0 during idle/preamble 0x0A, 1 on SFD 0x1D
.clkdiv 1
.in_pins 16
.shift_in right autopush 30
armed:
    wait 1 flag 0               ; arm only when burst launches (CS_n high during RX!)
    wait 0 pin SFD_PIN
    wait 1 pin SFD_PIN          ; t=0: SFD 5b11101 -> t=1 is Beat 0!
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    in pins, 5
    jmp armed
