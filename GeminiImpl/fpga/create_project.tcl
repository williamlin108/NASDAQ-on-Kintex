# ==============================================================================
# Vivado 2026.1 project builder for GeminiImpl (Alibaba Cloud AS02MC04, XCKU3P)
#
# Usage (from any directory; paths are relative to this script):
#   vivado -mode batch -source GeminiImpl/fpga/create_project.tcl
# or in the Vivado Tcl Console:
#   source GeminiImpl/fpga/create_project.tcl
#
# Creates GeminiImpl/fpga/build/GeminiImpl.xpr (deleted and rebuilt every run) with:
#   - every GeminiImpl/rtl/*.sv, tracker_pkg.sv first (the package every module imports)
#   - alibaba_cloud_fpga.xdc (board pins and clocks)
#   - xxv_ethernet_0 (create_eth_ip.tcl) and vio_0 / ila_0 (create_debug_ip.tcl)
#   - top module main
# The testbenches and tb/stubs are simulation/lint only and are not added.
#
# After it finishes, build the bitstream with:
#   launch_runs impl_1 -to_step write_bitstream -jobs 8
#   wait_on_run impl_1
# ==============================================================================

set gem_fpga_dir  [file normalize [file dirname [info script]]]
set gem_root_dir  [file normalize [file join $gem_fpga_dir ..]]
set gem_build_dir [file join $gem_fpga_dir build]

create_project GeminiImpl $gem_build_dir -part xcku3p-ffvb676-1-e -force
set_property target_language Verilog [current_project]

# RTL: tracker_pkg.sv first, then the rest in name order.
set gem_pkg [file join $gem_root_dir rtl tracker_pkg.sv]
set gem_rtl [lsort [glob -directory [file join $gem_root_dir rtl] *.sv]]
set gem_rtl [concat [list $gem_pkg] [lsearch -all -inline -not -exact $gem_rtl $gem_pkg]]
add_files -norecurse -fileset sources_1 $gem_rtl
set_property file_type SystemVerilog [get_files $gem_rtl]

# Board constraints.
add_files -norecurse -fileset constrs_1 [file join $gem_fpga_dir alibaba_cloud_fpga.xdc]

set_property top main [get_filesets sources_1]
update_compile_order -fileset sources_1

# IP cores (both scripts expect this project to be open).
source [file join $gem_fpga_dir create_eth_ip.tcl]
source [file join $gem_fpga_dir create_debug_ip.tcl]

set_property top main [get_filesets sources_1]
update_compile_order -fileset sources_1

puts "INFO: GeminiImpl project ready in $gem_build_dir (top = main)."
