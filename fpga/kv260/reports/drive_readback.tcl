# PMOD pin I/O properties as placed and routed: one file per build, read from its routed checkpoint
foreach d {fpga-3c48 fpga-3c fpga-3c12ma} {
  open_checkpoint $d/build/out/routed.dcp
  set f [open $d/build/out/drive_readback.txt w]
  puts $f "# Vivado [version -short]: open_checkpoint <build>/out/routed.dcp, then for each port of get_ports {pmod[*]}:"
  puts $f "# get_property {PACKAGE_PIN IOSTANDARD DRIVE SLEW}"
  foreach p [lsort -dictionary [get_ports {pmod[*]}]] {
    puts $f "$p PACKAGE_PIN=[get_property PACKAGE_PIN $p] IOSTANDARD=[get_property IOSTANDARD $p] DRIVE=[get_property DRIVE $p] SLEW=[get_property SLEW $p]"
  }
  close $f
  close_design
}
