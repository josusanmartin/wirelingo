# Check CTS before placement and timing repair. No clock editing.
source $::env(SCRIPTS_DIR)/openroad/common/io.tcl
read_current_odb
source $::env(SCRIPTS_DIR)/openroad/common/set_rc.tcl
set_propagated_clock [all_clocks]

set block [ord::get_db_block]
set limit $::env(MAX_FANOUT_CONSTRAINT)
set branches {}
set clocks 0
foreach inst [$block getInsts] {
    foreach port {CLK GATE A_CLK} {
        set pin [$inst findITerm $port]
        if {$pin eq "NULL"} { continue }
        set net [$pin getNet]
        if {$net eq "NULL"} { error "Unconnected clock input [$inst getName]/$port" }
        if {$port eq "A_CLK"} { lappend branches [$net getName] }
        incr clocks
    }
}
if {[llength [lsort -unique $branches]] != 3 || [llength $branches] != 3} {
    error "Expected one local clock branch per SRAM"
}
foreach net [$block getNets] {
    if {[$net getSigType] ne "CLOCK"} { continue }
    set loads 0
    foreach pin [$net getITerms] {
        if {[$pin getIoType] eq "INPUT"} { incr loads }
    }
    if {$loads > $limit} { error "[$net getName] has $loads loads, limit $limit" }
}
puts "CTS checked $clocks inputs and [llength $branches] separate SRAM branches"
estimate_parasitics -placement
write_views
