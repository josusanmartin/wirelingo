# Copyright 2020-2022 Efabless Corporation
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
source $::env(SCRIPTS_DIR)/openroad/common/io.tcl
read_current_odb

source $::env(SCRIPTS_DIR)/openroad/common/set_power_nets.tcl

# load the grid definitions
read_pdn_cfg

set arg_list [list]
if { $::env(PDN_SKIPTRIM) } {
    lappend arg_list -skip_trim
}
# run PDNGEN
if {[catch {log_cmd pdngen {*}$arg_list} errmsg]} {
    puts stderr $errmsg
    exit_unless_gui 1
} else {
    write_views
    report_design_area_metrics
}
# Adapted from LibreLane 3.1.0.dev4 scripts/openroad/pdn.tcl.
# Project.ExtendPowerStripes completes this partial grid. Check it after
# the DEF template, while the standard cells are still unplaced.
