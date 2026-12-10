# ==============================================================================
# Vivado 2026.1 Dual 10GBASE-R Ethernet PCS/PMA IP Generator (Alibaba AS02MC04)
#
# Usage (inside Vivado Tcl Console with Trader.xpr open):
#   source scripts/create_eth_ip.tcl
#
# Why BASE-R 64-bit XGMII PCS/PMA-only mode:
#   Configuring `xxv_ethernet` as `Ethernet PCS/PMA 64-bit` (10GBASE-R) requires
#   ZERO paid Ethernet MAC license in Vivado 2026.1 and connects directly to the
#   repo's custom low-latency `eth_xgmii_axis_mac` RTL cores over 64-bit XGMII.
#
# Hardware mapping (Quad 227 / Quad_X0Y3 on xcku3p-ffvb676-2-e):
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

  set_property -dict [list \
    CONFIG.CORE                       {Ethernet PCS/PMA 64-bit} \
    CONFIG.LINE_RATE                  {10} \
    CONFIG.NUM_OF_CORES               {2} \
    CONFIG.CLOCKING                   {Synchronous} \
    CONFIG.GT_GROUP_SELECT            {Quad_X0Y3} \
    CONFIG.GT_REF_CLK_FREQ            {156.25} \
    CONFIG.GT_DRP_CLK                 {100.00} \
    CONFIG.INCLUDE_SHARED_LOGIC       {1} \
    CONFIG.INCLUDE_USER_FIFO          {1} \
    CONFIG.INCLUDE_AXI4_INTERFACE     {0} \
    CONFIG.INCLUDE_STATISTICS_COUNTERS {0} \
  ] [get_ips $ip_name]

  generate_target {instantiation_template synthesis implementation simulation} [get_ips $ip_name]
  export_ip_user_files -of_objects [get_ips $ip_name] -no_script -sync -force -quiet

  # Enable the 10GbE GTY/PCS wrapper inside main.sv (`ifdef USE_XXV_ETH_IP)
  set cur_defs [get_property verilog_define [get_filesets sources_1]]
  if {[lsearch -exact $cur_defs "USE_XXV_ETH_IP=1"] < 0} {
    lappend cur_defs "USE_XXV_ETH_IP=1"
    set_property verilog_define $cur_defs [get_filesets sources_1]
  }

  puts "INFO: Created $ip_name (Dual 10GBASE-R 64-bit XGMII PCS/PMA) and enabled USE_XXV_ETH_IP=1 on sources_1."
}

create_dual_10g_pcs_pma
