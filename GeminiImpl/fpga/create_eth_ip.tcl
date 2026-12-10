# ==============================================================================
# Vivado 2026.1 Dual 10GBASE-R Ethernet PCS/PMA IP Generator (Alibaba AS02MC04)
#
# Usage: sourced by GeminiImpl/fpga/create_project.tcl (or by hand in the Vivado Tcl
# Console with the GeminiImpl project open):
#   source GeminiImpl/fpga/create_eth_ip.tcl
#
# Copied from V1/fpga/Trader/scripts/create_eth_ip.tcl. The only change: the V1 MAC
# file name eth_xgmii_axis_mac.sv is replaced by GeminiImpl's eth_rx_mac.sv. GeminiImpl's
# main.sv always instantiates the IP, so the USE_XXV_ETH_IP define is set but unused.
#
# Why BASE-R 64-bit XGMII PCS/PMA-only mode:
#   Configuring `xxv_ethernet` as `Ethernet PCS/PMA 64-bit` (10GBASE-R) requires
#   ZERO paid Ethernet MAC license in Vivado 2026.1 and connects directly to the
#   repo's custom low-latency `eth_xgmii_axis_mac` RTL cores over 64-bit XGMII.
#
# Hardware mapping (Quad 227 / Quad_X0Y3 on xcku3p-ffvb676-1-e):
#   - Refclk: 156.25 MHz on K7/K6 (`sfp_mgt_clk_p/n`)
#   - Core 0: SFP 1 (`GTYE4_CHANNEL_X0Y15`, A4/A3 RX, B7/B6 TX) -> ITCH RX
#   - Core 1: SFP 2 (`GTYE4_CHANNEL_X0Y14`, B2/B1 RX, D7/D6 TX) -> OUCH RX/TX
# ==============================================================================

proc create_dual_10g_pcs_pma {} {
  set ip_name "xxv_ethernet_0"

  if {[llength [get_ips -quiet $ip_name]] > 0} {
    puts "INFO: Removing existing IP '$ip_name' before regenerating..."
    remove_files -quiet [get_files -quiet "${ip_name}.xci"]
  }

  create_ip -name xxv_ethernet -vendor xilinx.com -library ip -module_name $ip_name

  # BASE_R_KR must be set explicitly: the 2026.1 default is BASE-KR, which pulls in the
  # licensed xxv_eth_basekr feature. LANEn_GT_LOC default to X0Y12/X0Y13, but the SFP
  # cage pins in alibaba_cloud_fpga.xdc are on X0Y15 (SFP 1) and X0Y14 (SFP 2).
  # CLOCKING and INCLUDE_USER_FIFO are locked in PCS/PMA mode (Asynchronous / 0).
  set_property -dict [list \
    CONFIG.CORE                       {Ethernet PCS/PMA 64-bit} \
    CONFIG.BASE_R_KR                  {BASE-R} \
    CONFIG.LINE_RATE                  {10} \
    CONFIG.NUM_OF_CORES               {2} \
    CONFIG.GT_GROUP_SELECT            {Quad_X0Y3} \
    CONFIG.LANE1_GT_LOC               {X0Y15} \
    CONFIG.LANE2_GT_LOC               {X0Y14} \
    CONFIG.GT_REF_CLK_FREQ            {156.25} \
    CONFIG.GT_DRP_CLK                 {100.00} \
    CONFIG.INCLUDE_SHARED_LOGIC       {1} \
    CONFIG.INCLUDE_AXI4_INTERFACE     {0} \
    CONFIG.INCLUDE_STATISTICS_COUNTERS {0} \
  ] [get_ips $ip_name]

  foreach {param want} {BASE_R_KR BASE-R LANE1_GT_LOC X0Y15 LANE2_GT_LOC X0Y14} {
    set got [get_property CONFIG.$param [get_ips $ip_name]]
    if {$got ne $want} {
      error "create_eth_ip.tcl: $ip_name CONFIG.$param is '$got', expected '$want'"
    }
  }

  generate_target {instantiation_template synthesis implementation simulation} [get_ips $ip_name]
  export_ip_user_files -of_objects [get_ips $ip_name] -no_script -sync -force -quiet

  # Enable the 10GbE GTY/PCS wrapper inside main.sv (`ifdef USE_XXV_ETH_IP)
  set cur_defs [get_property verilog_define [get_filesets sources_1]]
  if {[lsearch -exact $cur_defs "USE_XXV_ETH_IP=1"] < 0} {
    lappend cur_defs "USE_XXV_ETH_IP=1"
    set_property verilog_define $cur_defs [get_filesets sources_1]
  }

  # Vivado auto-disables the MAC file while USE_XXV_ETH_IP is off (it is then
  # outside the hierarchy) and does not re-enable it when the define appears.
  set_property is_enabled true [get_files eth_rx_mac.sv]
  update_compile_order -fileset sources_1

  puts "INFO: Created $ip_name (Dual 10GBASE-R 64-bit XGMII PCS/PMA) and enabled USE_XXV_ETH_IP=1 on sources_1."
}

create_dual_10g_pcs_pma
