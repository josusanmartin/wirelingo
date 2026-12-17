# Wirelingo Signal Lab

Open [Signal Lab](https://josusanmartin.com/wirelingo/lab/) or use the
[workbench](https://josusanmartin.com/wirelingo/lab/build.html). The
[offline kit](https://josusanmartin.com/wirelingo/lab/Wirelingo.zip) includes
Studio, the ISA manual, Signal Lab, Workbench, ten program sources and the guide.
Extract the full ZIP and open `index.html` in a current browser. The four
tools link to one another locally. External references and the 3D die link
require a connection. To check the extracted files run `sha256sum -c SHA256SUMS`.
The model checks and capture generator require a repository checkout.

## A short tour

- Workbench shares Studio’s syntax colors, line numbers and diagnostics.
  UART runs once when opened. Press **Assemble & Run** to get a numbered
  6,000-cycle result beside the button, including the received byte.
  A mismatch means the program assembled but the receiver did not recover
  the expected byte. Move the cursor to inspect V0 and the sampled PC.
  The selected line can repeat during delays and stalls. Edit the program
  and press Ctrl+Enter or Cmd+Enter. Other examples assemble locally.
  Check their behavior with the model commands shown. The word listing
  compares addresses with the original assembly, including table data.
- Switch protocols without moving the camera. The SRAM macros follow
  the released GDS, left to right 0, 2, 1 at the default orientation.
  Their bars show the fraction of each 256-word bank occupied by code
  and data. The bars say nothing about the read rate.

- Select Ethernet, Bad FCS, then Compare the two programs. The RMII input
  delivers two bits every 20 ns. On the matching frame the final field
  dibit is T139 and HIT rises at T149. The first checksum dibit arrives at
  T316. Flipping FCS bit 24 changes the input at T328. The header match
  still fires. The separate 10 Mb/s responder stays silent on the bad FCS.
- In USB, compare both paths clock by clock. Both second IN replies start
  SYNC at T705 at full speed. PC 112 can still choose the payload. Both
  reach PC 115 at T714, with different bytes in OSR. Click any cell to
  inspect the firmware or try new inputs in the behavioral model.
- Under Three cores, select epoch 7. Odd parity passes but one bit never
  returns to NULL. The next ARINC readback in epoch 8 still carries 9BD9.
  Those three epochs are archived Triad-Drand aligned digital pin examples.
- In Layout, separate the planes. Top-level GDS polygons and macro bounds
  have physical XY coordinates. The vertical scale, colors and logical
  block positions are illustrations.

## Reproduce from the repository root

Use Python 3.11+ with the standard library for the site build. The script
embeds the released Studio assembler and reads firmware directly from the
checkout. Run the following in a clean checkout with the test dependencies
in test/requirements.txt installed.

```sh
python3 web/lab/build.py out/lab
python3 web/lab/check.py all
```

For the optional browser checks install Playwright for Python and its
Chromium browser, then run `python3 web/lab/src/browser_check.py out/lab`.
For a fresh Ethernet capture use Icarus 13, cocotb 2.0.1 and GNU Make.

```sh
bash web/lab/capture.sh out/captures ethernet
python3 web/lab/pack.py out/captures
```

This checks the fresh Ethernet records against the embedded ones. Use
`bash web/lab/capture.sh out/captures usb` for the eight USB records,
then run `python3 web/lab/verify_usb.py out/captures`.
For RTL details read src/eth_capture.py and src/scope_capture.py under
web/lab. The initial firmware load and USB configuration precede the
displayed capture. The control SPI port is deselected during the displayed
transactions. Each row samples a falling clock edge. PC is the address
presented before the next rising edge. Table reads share the instruction bus.

The USB and Ethernet traces come from zero-delay top-level RTL with SRAM.
Digital interfaces stop at the tile boundary. External PHY, line driver,
board timing, electrical compliance and silicon performance are outside
these experiments. The replay clock is slowed for inspection. The editable
models calculate transaction outcomes and do not run the RTL in a browser.

To reproduce the physical textures with gdstk 1.0.3 and Pillow 13.0.0,
run `python3 web/lab/src/geometry.py out/masks`. The PNGs in assets/ have
transparent backgrounds. Each .b64 record is base64 of a zlib-compressed
JSON document. Use the Evidence button for human-readable trace exports.
