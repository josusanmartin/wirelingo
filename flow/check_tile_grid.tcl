# Read the exact post-template ODB. No writes to design views.
source $::env(_TCL_ENV_IN)
read_db $::env(CURRENT_ODB)
set failed {}
foreach net {VPWR VGND} {
    set dbnet [[ord::get_db_block] findNet $net]
    if {$dbnet eq "NULL" || ![llength [$dbnet getSWires]]} {
        error "Missing power grid on $net"
    }
    set report [file join $::env(STEP_DIR) $net-grid-errors.rpt]
    # OpenROAD creates an error report only on violations.
    close [open $report w]
    if {[catch {check_power_grid -net $net -error_file $report} ok] ||
        $ok ne "1" || [file size $report] != 0} {
        lappend failed "$net ($ok)"
    }
}
if {[llength $failed]} { error "Power grid check failed for [join $failed {, }]" }
