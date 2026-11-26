# Wirelingo in OCaml

A second implementation of Wirelingo in OCaml: the RTL in
[Hardcaml](https://github.com/janestreet/hardcaml), and the assembler, cycle model and
host tools. The chip stays the Verilog in `src/`. Nothing here replaces it; this port has
to be shown equal to it, and [docs/hardcaml-port.md](../docs/hardcaml-port.md) says what is
proved, how, and what is not done.

| directory | what |
|---|---|
| `rtl/` | every module of `src/` in Hardcaml (`Signal`, `Always`, `Interface`, `Hierarchy`) |
| `bin/gen_rtl` | writes the Verilog; `tapeout` is the 8x4 chip (3 cores), `fallback` its 2-core fallback |
| `formal/` | proof of the generated Verilog against `src/` (yosys, ABC) |
| `asm/` | the assembler (`tools/pe/asm.py`), `isa.py`, `host.py`, `profile.py` |
| `sim/` | the cycle model (`sim.py`, `line.py`) and `modelhost.py` |
| `bin/wl_asm`, `wl_export`, `wl_run` | assemble; export for MicroPython; run on the model |
| `bin/wl_simcheck` | the OCaml model driven by a stimulus stream, compared every cycle |
| `test/` | parity and lockstep harnesses against the Python tools and the RTL |
| `wave_test/` | Hardcaml waveform expect tests with assertions (`dune test`) |
| `scripts/` | toolchain setup, cocotb runner, `evidence.sh` (all gates) |

## Build

Tested with OCaml 5.3.0, dune 3.24.2, hardcaml v0.17.1. `scripts/setup_runner.sh SYSROOT`
installs them under the home directory, without sudo. Then:

```
export OPAMROOT=$HOME/.opam PATH=$HOME/.local/bin:$PATH \
       LIBRARY_PATH=SYSROOT/usr/lib/x86_64-linux-gnu
eval "$(opam env --switch=wl --set-switch)"
cd ocaml && dune build && dune test
```

`LIBRARY_PATH` is only needed where libgmp-dev is missing, as on runner1.

## Use

```
_build/default/bin/gen_rtl.exe tapeout OUT          # OUT/wirelingo_hc.v and friends (fallback, flop4)
_build/default/bin/wl_asm.exe ../firmware/uart_rx.pasm -D RX=16
_build/default/bin/wl_export.exe ../firmware/uart_tx.pasm --out-pins 8,1 --side-pins 8 \
    --clkdiv 52.083                                 # 115200 baud at 48 MHz, core 0 of the 3-core chip
_build/default/bin/wl_run.exe ../firmware/uart_tx.pasm --define TX=8 --out-pins 8,1 \
    --clkdiv 2 --push 0x55 --cycles 4000            # source to pin changes, OCaml only
```

`wl_export` checks the release chip's geometry unless told otherwise, as `python -m pe.export`
does: `--profile pkg3` (3 cores, so `--core 0`, `1` or `2`) is the default, `tapeout` is the
2-core profile and `full` has 4. A source, option-value or geometry error is one line on
stderr, with `pe.export`'s message, and exit status 2; so is a missing file or an unknown
option, in `wl_export`'s own words. A caller's define (`-D` for `wl_asm`, `--define` or `-D`
for `wl_export`) wins over a `.define` of the same name in the file, as in `asm.py`.

## Check

Run these on runner1 (heavy compute does not belong on the shared box):

```
formal/equiv_port.sh -j 4 --mutants OUT      # proof against src/, 3 cores
formal/equiv_port.sh -j 4 --mutants --build fallback OUT2   # the same at 2 cores
scripts/run_cocotb.sh WORK test lockstep     # the repo's cocotb suites on the generated Verilog
scripts/stage3_model_suite.sh OUT            # model suite, every Chip in lockstep with OCaml
python3 test/asm_parity.py --fuzz 5000       # assembler against asm.py (--corpus adds the model suite's calls)
python3 test/host_parity.py                  # wl_export against host.py and export.py
python3 test/run_parity.py                   # wl_run against modelhost.py
scripts/evidence.sh OUT                      # everything, with floors on the counts
```

`firmware/swd_probe.pasm` and SWD tools are excluded everywhere.
