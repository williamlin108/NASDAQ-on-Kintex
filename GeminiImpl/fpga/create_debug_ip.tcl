# ==============================================================================
# Vivado 2026.1 debug IP generator for GeminiImpl (VIO + ILA, no license needed)
#
# Usage: sourced by GeminiImpl/fpga/create_project.tcl (or by hand in the Vivado Tcl
# Console with the GeminiImpl project open):
#   source GeminiImpl/fpga/create_debug_ip.tcl
#
# vio_0 (Hardware Manager control panel, clocked by main.sv's clk = tx_mii_clk_0):
#   probe_in0  [0:0]  fault        global latched fault flag
#   probe_in1  [3:0]  fault_code   fault_code_e from tracker_pkg (first fault wins)
#   probe_out0 [0:0]  rst          one synchronous reset for all user logic, init 0
#   probe_out1 [0:0]  trade_enable 1 = decision may trade, init 0 = trading off
#
# ila_0 (watches the tracker; port order must match the ila_0 instance in main.sv).
# The free (BASIC) Vivado license allows at most 5 ILA probes: more fails synthesis with
# [Chipscope 16-620]. Total width is not limited, so signals are packed, MSB first:
#   probe0  [65:0]  {best bid valid, best bid price[31:0], best ask valid, best ask price[31:0]}
#   probe1  [63:0]  {shares_before[31:0], shares_after[31:0]}
#   probe2  [34:0]  {decision state[2:0], position[31:0]}
#   probe3  [64:0]  {last interval volume[31:0], volume derivative[32:0] (signed)}
#   probe4  [1:0]   {req_valid, fault}
# To trigger on one field, set the other bits of that probe to X in Hardware Manager.
# ==============================================================================

# Creates (or recreates) one IP from a property dictionary and generates its targets.
proc gem_create_ip {ip_name ip_type props} {
  if {[llength [get_ips -quiet $ip_name]] > 0} {
    puts "INFO: Removing existing IP '$ip_name' before regenerating..."
    remove_files -quiet [get_files -quiet "${ip_name}.xci"]
  }
  create_ip -name $ip_type -vendor xilinx.com -library ip -module_name $ip_name
  set_property -dict $props [get_ips $ip_name]
  generate_target {instantiation_template synthesis implementation simulation} [get_ips $ip_name]
  export_ip_user_files -of_objects [get_ips $ip_name] -no_script -sync -force -quiet
}

# VIO: two inputs (fault, fault_code), two outputs (rst, trade_enable), both outputs start
# at 0 so the design comes up out of reset with trading off.
gem_create_ip vio_0 vio [list \
  CONFIG.C_NUM_PROBE_IN         {2} \
  CONFIG.C_NUM_PROBE_OUT        {2} \
  CONFIG.C_EN_PROBE_IN_ACTIVITY {0} \
  CONFIG.C_PROBE_IN0_WIDTH      {1} \
  CONFIG.C_PROBE_IN1_WIDTH      {4} \
  CONFIG.C_PROBE_OUT0_WIDTH     {1} \
  CONFIG.C_PROBE_OUT1_WIDTH     {1} \
  CONFIG.C_PROBE_OUT0_INIT_VAL  {0x0} \
  CONFIG.C_PROBE_OUT1_INIT_VAL  {0x0} \
]

# ILA: 5 probes (the BASIC license limit), 232 bits wide, 1024 samples deep (about 7 block
# RAMs). Depth is our choice: enough to see a few hundred messages around a trigger.
set gem_ila_widths {66 64 35 65 2}
set gem_ila_props [list \
  CONFIG.C_NUM_OF_PROBES     [llength $gem_ila_widths] \
  CONFIG.C_DATA_DEPTH        {1024} \
  CONFIG.C_INPUT_PIPE_STAGES {0} \
]
for {set i 0} {$i < [llength $gem_ila_widths]} {incr i} {
  lappend gem_ila_props CONFIG.C_PROBE${i}_WIDTH [lindex $gem_ila_widths $i]
}
gem_create_ip ila_0 ila $gem_ila_props

update_compile_order -fileset sources_1
puts "INFO: Created vio_0 (2 in / 2 out) and ila_0 ([llength $gem_ila_widths] probes)."
