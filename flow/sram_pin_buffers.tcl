# Bound SRAM input slew and output load. The slow library limits A_DOUT
# to 64 fF and A_ADDR input transition to 595.2 ps. Drive the fetch-loop
# address at its source. Isolate long data inputs at the macro and keep
# the antenna diode on the same side of the buffer as its pin.
namespace eval protoemu_sram_pins {
    variable in_cell sg13cmos5l_buf_4
    variable out_cell sg13cmos5l_buf_8

    proc driver {net} {
        foreach it [$net getITerms] { if {[$it getIoType] eq "OUTPUT"} { return $it } }
        return ""
    }

    proc pin_xy {it} {
        set b [$it getBBox]
        set x [expr {([$b xMin] + [$b xMax]) / 2}]
        set y [expr {([$b yMin] + [$b yMax]) / 2}]
        return [list [ord::dbu_to_microns $x] [ord::dbu_to_microns $y]]
    }

    # a get_pins pattern for an odb pin: STA names carry plain brackets where
    # odb instance names carry escaped ones, so every bracket becomes "?"
    # (the caller checks that exactly one pin matched)
    proc pname {it} {
        set n "[[$it getInst] getName]/[[$it getMTerm] getName]"
        return [string map [list "\\\[" ? "\\\]" ? "\[" ? "\]" ?] $n]
    }

    proc run {} {
        variable in_cell
        variable out_cell
        set block [ord::get_db_block]
        set nin 0
        set nout 0
        set nup 0
        foreach inst [$block getInsts] {
            if {![string match RM_IHPSG13_* [[$inst getMaster] getName]]} { continue }
            foreach it [$inst getITerms] {
                set m [[$it getMTerm] getName]
                set net [$it getNet]
                if {$net eq "NULL" || [$net getSigType] ne "SIGNAL"} { continue }
                if {[string match A_BIST* $m] || $m in {A_CLK A_MEN A_DLY}} { continue }
                if {[$it getIoType] eq "INPUT"} {
                    set drv [driver $net]
                    if {$drv eq ""} { continue }
                    set dm [[[$drv getInst] getMaster] getName]
                    if {[string match sg13cmos5l_tie* $dm]} { continue }
                    if {[string match A_ADDR* $m]} {
                        if {[string match sg13cmos5l_buf_* $dm]} {
                            if {$dm ni {sg13cmos5l_buf_8 sg13cmos5l_buf_16}} {
                                set cell [get_cells [string map [list "\\\[" ? "\\\]" ? "\[" ? "\]" ?] [[$drv getInst] getName]]]
                                if {[llength $cell] != 1} { error "cell lookup failed: [[$drv getInst] getName]" }
                                replace_cell $cell [lindex [get_lib_cells */sg13cmos5l_buf_8] 0]
                                puts "SRAM_PIN_BUFFERS [$inst getName]/$m: address driver $dm -> sg13cmos5l_buf_8"
                                incr nup
                            }
                            continue
                        }
                        set loads [list [pname $it]]
                        foreach o [$net getITerms] {
                            set on [[$o getInst] getName]
                            if {[$o getIoType] eq "INPUT" && [[[$o getInst] getMaster] getName] eq "sg13cmos5l_antennanp"
                                && [string first "ANTENNA_" $on] == 0 && [string first "sram" $on] >= 0} {
                                lappend loads [pname $o]
                            }
                        }
                        set pins [get_pins $loads]
                        if {[llength $pins] != [llength $loads]} { error "pin lookup failed: $loads" }
                        lassign [[$drv getInst] getLocation] dx dy
                        insert_buffer -buffer_cell sg13cmos5l_buf_8 -load_pins $pins \
                            -buffer_name sram_addrbuf_ -net_name sram_addrnet_ \
                            -location [list [ord::dbu_to_microns $dx] [ord::dbu_to_microns $dy]]
                        puts "SRAM_PIN_BUFFERS [$inst getName]/$m: buf_8 at its $dm driver"
                        incr nin
                        continue
                    }
                    # the pin and its antenna diode move behind the new buffer
                    set loads [list [pname $it]]
                    foreach o [$net getITerms] {
                        set on [[$o getInst] getName]
                        if {[$o getIoType] eq "INPUT" && [[[$o getInst] getMaster] getName] eq "sg13cmos5l_antennanp"
                            && [string first "ANTENNA_" $on] == 0 && [string first "sram" $on] >= 0} {
                            lappend loads [pname $o]
                        }
                    }
                    set pins [get_pins $loads]
                    if {[llength $pins] != [llength $loads]} { error "pin lookup failed: $loads" }
                    insert_buffer -buffer_cell $in_cell -load_pins $pins \
                        -buffer_name sram_inbuf_ -net_name sram_innet_ -location [pin_xy $it]
                    incr nin
                } elseif {[$it getIoType] eq "OUTPUT"} {
                    set fixed 0
                    foreach o [$net getITerms] {
                        if {[$o getIoType] ne "INPUT"} { continue }
                        set om [[[$o getInst] getMaster] getName]
                        if {$om eq "sg13cmos5l_buf_16"} {
                            set cell [get_cells [string map [list "\\\[" ? "\\\]" ? "\[" ? "\]" ?] [[$o getInst] getName]]]
                            if {[llength $cell] != 1} { error "cell lookup failed: [[$o getInst] getName]" }
                            replace_cell $cell [lindex [get_lib_cells */$out_cell] 0]
                            set fixed 1
                        }
                    }
                    if {$fixed} {
                        puts "SRAM_PIN_BUFFERS [$inst getName]/$m: buf_16 load sized down to $out_cell"
                        incr nout
                    }
                }
            }
        }
        puts "SRAM_PIN_BUFFERS_COMPLETE $nin inputs buffered, $nup address drivers upsized, $nout output loads sized down"
    }
}
