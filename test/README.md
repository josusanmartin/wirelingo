# protoemu tests

* `test.py`: top-level cocotb tests through the real SPI host port (UART, SPI,
  I2C, USB low-speed device, 10BASE-T TX, FIFO read race, the reverse-engineering
  demo: capture, I2C clone and the capture rate), on the SRAM build.
* `test_post_freeze.py`, `test_bench_fw.py`: firmware written after the freeze,
  loaded through the SPI port. Each test specifies the firmware and expectations.
* `test_lockstep.py`: RTL vs the golden model (`tools/pe/sim.py`) on random
  programs, pins and host traffic, compared every cycle (`TB=chip`).
* `test_line_lockstep.py`: the same harness on the line unit's core-0 side
  (every END mode under every code, an entry queued as the queue empties,
  IN LINE takes of NRZ/NRZI frames): `make TB=chip COCOTB_TEST_MODULES=test_line_lockstep`.
* `test_hostport_edges.py`: host-port corners through the pins (a read across a
  FIFO address, a read cut one SCK short, `uo[6:4]` in each read phase):
  `make COCOTB_TEST_MODULES=test_hostport_edges`.
* `model/`: firmware on the cycle-accurate model, assembler and driver tests (pytest).
* USB full-speed tests include `model/test_usb_fs.py` and
  `test.py::test_usb_fs_device`.

```sh
make                                   # top-level tests (3 cores, 3 SRAM banks, 8-deep FIFOs)
LOCKSTEP_SEEDS=200 make TB=chip PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3   # lockstep, the 8x4 release configuration
LOCKSTEP_SEEDS=200 make TB=chip PE_NCORES=2 PE_NBANKS=2 PE_FIFO_LOG2=3 SIM_BUILD=sim_build/lockstep2   # the 2-core build
make TB=chip IMEM=flop                 # 4-core flop build (faster)
# Functional gate simulation from the test directory, using the release netlist.
work=$(mktemp -d)
python3 ../docs/judge/fetch_pdk_models.py --out "$work/pdk"
make GATES=yes FST=-none PDK_ROOT="$work/pdk" GATE_LEVEL_NETLIST="$PWD/../gds/tt_um_josusanmartin_protoemu.v" COCOTB_RESULTS_FILE=gate.xml
python3 check_results.py gate.xml 33
cd .. && PYTHONPATH=tools python -m pytest test/model
```

Waveforms: `make` writes `wave.fst` in its `$(SIM_BUILD)` directory under `sim_build/` (test/Makefile passes `+DUMP_FILE=$(SIM_BUILD)/wave.fst`; tb.v writes `tb.fst` only without that plusarg). Open it with `gtkwave <that wave.fst> tb.gtkw` or `surfer <that wave.fst>`.
