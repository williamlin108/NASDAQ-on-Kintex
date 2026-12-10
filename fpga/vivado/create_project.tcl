# ==============================================================================
# Vivado 2026.1 project builder for the ITCH tracker (Alibaba Cloud AS02MC04, XCKU3P)
#
# Usage (from any directory; paths are relative to this script):
#   vivado -mode batch -source fpga/vivado/create_project.tcl
# or in the Vivado Tcl Console:
#   source fpga/vivado/create_project.tcl
#
# Creates fpga/vivado/build/tracker.xpr (deleted and rebuilt every run; git-ignored) with:
#   - every fpga/rtl/*.sv, tracker_pkg.sv first (the package every module imports)
#   - alibaba_cloud_fpga.xdc (board pins and clocks)
#   - xxv_ethernet_0 (create_eth_ip.tcl) and vio_0 / ila_0 (create_debug_ip.tcl)
#   - top module main
#   - IP cache in fpga/vivado/ip_cache (committed): when an IP's settings match a cached
#     entry, Vivado reuses its out-of-context synthesis instead of re-running it
# The testbenches and tb/stubs are simulation/lint only and are not added.
#
# After it finishes, build the bitstream with:
#   launch_runs impl_1 -to_step write_bitstream -jobs 8
#   wait_on_run impl_1
# ==============================================================================

set trk_vivado_dir [file normalize [file dirname [info script]]]
set trk_fpga_dir   [file normalize [file join $trk_vivado_dir ..]]
set trk_build_dir  [file join $trk_vivado_dir build]
set trk_cache_dir  [file join $trk_vivado_dir ip_cache]

create_project tracker $trk_build_dir -part xcku3p-ffvb676-1-e -force

# Shared IP cache (see header). Must be set before any IP is created.
file mkdir $trk_cache_dir
set_property ip_output_repo $trk_cache_dir [current_project]
set_property ip_cache_permissions {read write} [current_project]
set_property target_language Verilog [current_project]

# RTL: tracker_pkg.sv first, then the rest in name order.
set trk_pkg [file join $trk_fpga_dir rtl tracker_pkg.sv]
set trk_rtl [lsort [glob -directory [file join $trk_fpga_dir rtl] *.sv]]
set trk_rtl [concat [list $trk_pkg] [lsearch -all -inline -not -exact $trk_rtl $trk_pkg]]
add_files -norecurse -fileset sources_1 $trk_rtl
set_property file_type SystemVerilog [get_files $trk_rtl]

# Board constraints.
add_files -norecurse -fileset constrs_1 [file join $trk_vivado_dir alibaba_cloud_fpga.xdc]

set_property top main [get_filesets sources_1]
update_compile_order -fileset sources_1

# IP cores (both scripts expect this project to be open).
source [file join $trk_vivado_dir create_eth_ip.tcl]
source [file join $trk_vivado_dir create_debug_ip.tcl]

set_property top main [get_filesets sources_1]
update_compile_order -fileset sources_1

puts "INFO: tracker project ready in $trk_build_dir (top = main)."
