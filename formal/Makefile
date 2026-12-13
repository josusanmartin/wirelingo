# SymbiYosys proofs. Needs sby + yices (OSS CAD Suite).
#   make          # all proofs + covers
#   fifos: the FIFO pair (incl. FJOIN_TX) vs reference queues, depths 4 and 8
#   hostport: host port bus safety (SCK and clk unconstrained)
#   hostport_ref: host port vs a pin-level reference model of the protocol:
#          address/data order, read snapshot/commit/cancel, CS_n and reset
#          at any time (k-induction) + covers (docs/formal-hostport.md)
#   core/core0/core2: core safety invariants at FIFO depth 4, indices 1/0/2
#   core8: the same invariants at depth 8, indices 0/1/2 (8x4 and fallback)
# Core 0 also proves the line-unit handshake contract, at both depths.
#   line:  line unit: queue bounds, the Manchester phase never wraps (any config, pins, timing)
#   core_isa: full single-cycle ISA v0.3 equivalence (src/pe_core.sv vs independent golden
#          core_isa_ref.sv) across all 2^32 instruction encodings, cores 0/1/2, FIFO depth 8
#   chip_isolation: full-chip 3-core relational live-reload non-interference (cores 0/1/2),
#          active-core pin-ownership exclusivity & open-drain safety, concrete 3x256x32 IMEM
#   top_wrapper: src/project.v seam (quad-read io_oe mux, uo_out[3:0] non-interference,
#          bus_* wiring, ena miter, 2-flop async-assert/sync-deassert rst_s, real pe_hostport)
#   line_equiv: full cycle-by-cycle functional equivalence of src/pe_line.sv (NRZ/NRZI/
#          bit-stuffing/USB EOP/Manchester TX+RX+23-bit CDR) vs independent line_equiv_ref.sv
#   chip_mmio: full MMIO & inter-core fabric equivalence of src/pe_chip.sv (shipping 3c3b8f,
#          real pe_cg latches & negedge rx_n1 sampler, V0..V7, F0..F7, SYNC_BYPASS, OD_MASK)
# Not in `all` (slow): hostport_ref_cover1 (1-bit covers, ~300 steps),
# hostport_mutants (planted RTL bugs the hostport_ref properties must catch), and
# highroi_mutants (20 planted RTL bugs for core_isa and chip_isolation).
# Not in `all` or CI: equiv, the RTL-vs-netlist equivalence check of a
# hardening run (docs/equivalence.md; heavy, run it on runner1):
#   make -C formal equiv RUN=~/protoemu-flow/protoemu-exp-fo6 [OUT=dir] [JOBS=4] [EQUIV_FLAGS=--mutants]
SBY ?= sby
JOBS ?= 2
all: fifos hostport hostport_ref core core0 core2 core8 core_cover line pe_cg_equiv core_isa chip_isolation top_wrapper line_equiv chip_mmio
fifos:
	$(SBY) -f fifos.sby
hostport:
	$(SBY) -f hostport.sby
hostport_ref:
	$(SBY) -f hostport_ref.sby prove cover
hostport_ref_cover1:
	$(SBY) -f hostport_ref.sby cover1
hostport_mutants:
	python3 hostport_mutants.py -j $(JOBS)
core:
	$(SBY) -f core.sby prove
core0:
	$(SBY) -f core.sby prove0
core2:
	$(SBY) -f core.sby prove2
core8:
	$(SBY) -f core.sby prove8_0
	$(SBY) -f core.sby prove8_1
	$(SBY) -f core.sby prove8_2
core_cover:
	$(SBY) -f core.sby cover0
line:
	$(SBY) -f line.sby
pe_cg_equiv:
	$(SBY) -f pe_cg_equiv.sby
core_isa:
	$(SBY) -f core_isa.sby
chip_isolation:
	$(SBY) -f chip_isolation.sby
top_wrapper:
	$(SBY) -f top_wrapper.sby
line_equiv:
	$(SBY) -f line_equiv.sby
chip_mmio:
	$(SBY) -f chip_mmio.sby
highroi_mutants:
	python3 formal_highroi_mutants.py -j $(JOBS)
tier2_mutants:
	python3 formal_tier2_mutants.py -j $(JOBS)
equiv:
	@test -n "$(RUN)" || { echo "usage: make -C formal equiv RUN=<hardening run dir> [OUT=dir]"; exit 2; }
	equiv/equiv_check.sh -j $(JOBS) $(EQUIV_FLAGS) $(RUN) $(OUT)
clean:
	rm -rf fifos_cover8 fifos_prove4 fifos_prove8 hostport_prove hostport_cover core_prove core_prove0 core_prove2 core_prove8_0 core_prove8_1 core_prove8_2 core_cover0 line_prove line_cover pe_cg_equiv_prove pe_cg_equiv_cover \
	       hostport_ref_prove hostport_ref_cover hostport_ref_cover1 hostport_ref_mutant \
	       core_isa_prove_c0 core_isa_prove_c1 core_isa_prove_c2 core_isa_cover_c0 \
	       chip_isolation_reload_c0 chip_isolation_reload_c1 chip_isolation_reload_c2 chip_isolation_active_pins chip_isolation_imem_concrete chip_isolation_cover \
	       top_wrapper_prove top_wrapper_real_host top_wrapper_cover \
	       line_equiv_prove line_equiv_cover chip_mmio_prove chip_mmio_cover
.PHONY: all fifos hostport hostport_ref hostport_ref_cover1 hostport_mutants core core0 core2 core8 core_cover line pe_cg_equiv core_isa chip_isolation top_wrapper line_equiv chip_mmio highroi_mutants tier2_mutants equiv clean
