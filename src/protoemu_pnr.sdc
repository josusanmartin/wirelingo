# Implementation only. The independent signoff SDC enables latch borrowing.
source [file join [file dirname $::env(PNR_SDC_FILE)] protoemu.sdc]
set_disable_timing -from D -to Q [get_lib_cells */sg13cmos5l_dlhq_1]
set_clock_uncertainty -setup [expr {$::env(CLOCK_UNCERTAINTY_CONSTRAINT) + 0.75}] [get_clocks clk]
set_max_transition 1.0 [current_design]
