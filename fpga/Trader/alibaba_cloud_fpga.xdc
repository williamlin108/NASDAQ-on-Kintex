# ==============================================================================
# Alibaba Cloud AS02MC04 FPGA Board Constraints (Kintex UltraScale+)
# Part: xcku3p-ffvb676-2-e
# Cross-checked against Corundum AS02MC04 BSP & EssenceIA schematic reverse-eng.
#
# BANK VOLTAGE NOTE:
#   HD Banks 86 and 87 carry 3.3 V signals (SFP+ sideband, I2C, PCIe PERST#), so
#   their physical VCCO rail is 3.3 V. Assigning LVCMOS18 in a 3.3 V bank fails
#   Vivado DRC (BIVC-1). All user LEDs and sideband I/Os in Banks 86/87 use
#   LVCMOS33.
#
# SFP28 CAGE NOTE (AS02MC04 PCB):
#   SFP TX_DISABLE and RS0/RS1 rate-select pins are NOT routed to the FPGA on
#   the AS02MC04 PCB; optical/DAC transmitters are hardwired enabled on the card.
# ==============================================================================

# ------------------------------------------------------------------------------
# Bitstream & Configuration (UltraScale+ Bank 0 is 1.8 V, Quad-SPI Flash)
# ------------------------------------------------------------------------------
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property CFGBVS GND [current_design]

# ------------------------------------------------------------------------------
# Clocks
# ------------------------------------------------------------------------------
# 100 MHz differential oscillator (HP Bank 67)
set_property -dict {LOC E18 IOSTANDARD LVDS DIFF_TERM_ADV TERM_100} [get_ports diff_100mhz_clk_p]
set_property -dict {LOC D18 IOSTANDARD LVDS DIFF_TERM_ADV TERM_100} [get_ports diff_100mhz_clk_n]
create_clock -period 10.000 -name clk_100mhz [get_ports diff_100mhz_clk_p]

# 156.25 MHz SFP28 GTY reference clock (Quad 227 / MGTREFCLK0_227)
# Guarded with -quiet so standalone synthesis (before create_eth_ip.tcl) emits
# zero unmatched-port warnings, while USE_XXV_ETH_IP synthesis binds automatically.
set_property -quiet -dict {LOC K7} [get_ports -quiet sfp_mgt_clk_p]
set_property -quiet -dict {LOC K6} [get_ports -quiet sfp_mgt_clk_n]
create_clock -quiet -period 6.400 -name sfp_mgt_clk [get_ports -quiet sfp_mgt_clk_p]

# ------------------------------------------------------------------------------
# Reset (PCIe PERST#, active-low, HD Bank 86)
# ------------------------------------------------------------------------------
set_property -dict {LOC A9 IOSTANDARD LVCMOS33 PULLUP true} [get_ports pcie_perstn_rst]
set_false_path -from [get_ports pcie_perstn_rst]

# ------------------------------------------------------------------------------
# User LEDs (HD Banks 86/87, 3.3 V VCCO: R/G in 87, H and 1-4 in 86)
# ------------------------------------------------------------------------------
set_property -dict {LOC A13 IOSTANDARD LVCMOS33 SLEW SLOW DRIVE 12} [get_ports GPIO_LED_R]
set_property -dict {LOC A12 IOSTANDARD LVCMOS33 SLEW SLOW DRIVE 12} [get_ports GPIO_LED_G]
set_property -dict {LOC B9  IOSTANDARD LVCMOS33 SLEW SLOW DRIVE 12} [get_ports GPIO_LED_H]
set_property -dict {LOC B11 IOSTANDARD LVCMOS33 SLEW SLOW DRIVE 12} [get_ports GPIO_LED_1]
set_property -dict {LOC C11 IOSTANDARD LVCMOS33 SLEW SLOW DRIVE 12} [get_ports GPIO_LED_2]
set_property -dict {LOC A10 IOSTANDARD LVCMOS33 SLEW SLOW DRIVE 12} [get_ports GPIO_LED_3]
set_property -dict {LOC B10 IOSTANDARD LVCMOS33 SLEW SLOW DRIVE 12} [get_ports GPIO_LED_4]

# ------------------------------------------------------------------------------
# SFP 1 (10GbE Inbound MoldUDP64 / ITCH 5.0 Market Data)
#   GTY Channel: GTYE4_CHANNEL_X0Y15 (Quad 227, Channel 3)
#   TX_DISABLE / RS0 / RS1: hardwired enabled on AS02MC04 PCB (not on FPGA)
# ------------------------------------------------------------------------------
set_property -quiet -dict {LOC B7} [get_ports -quiet sfp_1_txp]
set_property -quiet -dict {LOC B6} [get_ports -quiet sfp_1_txn]
set_property -quiet -dict {LOC A4} [get_ports -quiet sfp_1_rxp]
set_property -quiet -dict {LOC A3} [get_ports -quiet sfp_1_rxn]

set_property -dict {LOC D14 IOSTANDARD LVCMOS33 PULLUP true}        [get_ports SFP_1_MOD_DEF_0]
set_property -dict {LOC B14 IOSTANDARD LVCMOS33 PULLUP true}        [get_ports SFP_1_TX_FAULT]
set_property -dict {LOC D13 IOSTANDARD LVCMOS33 PULLUP true}        [get_ports SFP_1_LOS]
set_property -dict {LOC B12 IOSTANDARD LVCMOS33 SLEW SLOW DRIVE 12} [get_ports SFP_1_LED]
set_property -dict {LOC C14 IOSTANDARD LVCMOS33 PULLUP true}        [get_ports IIC_SDA_SFP_1]
set_property -dict {LOC C13 IOSTANDARD LVCMOS33 PULLUP true}        [get_ports IIC_SCL_SFP_1]

# ------------------------------------------------------------------------------
# SFP 2 (10GbE Bidirectional SoupBinTCP / OUCH 4.2 Order Execution)
#   GTY Channel: GTYE4_CHANNEL_X0Y14 (Quad 227, Channel 2)
#   TX_DISABLE / RS0 / RS1: hardwired enabled on AS02MC04 PCB (not on FPGA)
# ------------------------------------------------------------------------------
set_property -quiet -dict {LOC D7} [get_ports -quiet sfp_2_txp]
set_property -quiet -dict {LOC D6} [get_ports -quiet sfp_2_txn]
set_property -quiet -dict {LOC B2} [get_ports -quiet sfp_2_rxp]
set_property -quiet -dict {LOC B1} [get_ports -quiet sfp_2_rxn]

set_property -dict {LOC E11 IOSTANDARD LVCMOS33 PULLUP true}        [get_ports SFP_2_MOD_DEF_0]
set_property -dict {LOC F9  IOSTANDARD LVCMOS33 PULLUP true}        [get_ports SFP_2_TX_FAULT]
set_property -dict {LOC E10 IOSTANDARD LVCMOS33 PULLUP true}        [get_ports SFP_2_LOS]
set_property -dict {LOC C12 IOSTANDARD LVCMOS33 SLEW SLOW DRIVE 12} [get_ports SFP_2_LED]
set_property -dict {LOC D11 IOSTANDARD LVCMOS33 PULLUP true}        [get_ports IIC_SDA_SFP_2]
set_property -dict {LOC D10 IOSTANDARD LVCMOS33 PULLUP true}        [get_ports IIC_SCL_SFP_2]

# ------------------------------------------------------------------------------
# Asynchronous Status Input & LED Output Timing Exceptions
# ------------------------------------------------------------------------------
set_false_path -to [get_ports {GPIO_LED_R GPIO_LED_G GPIO_LED_H GPIO_LED_1 GPIO_LED_2 GPIO_LED_3 GPIO_LED_4 SFP_1_LED SFP_2_LED}]
set_false_path -from [get_ports {SFP_1_MOD_DEF_0 SFP_1_TX_FAULT SFP_1_LOS IIC_SDA_SFP_1 IIC_SCL_SFP_1 SFP_2_MOD_DEF_0 SFP_2_TX_FAULT SFP_2_LOS IIC_SDA_SFP_2 IIC_SCL_SFP_2}]

# ==============================================================================
# Unused Board Interfaces (commented out to avoid unmatched-port warnings)
# ==============================================================================
#
# -- Onboard I2C EEPROMs (HD Bank 86) --
# set_property -dict {LOC G10 IOSTANDARD LVCMOS33 PULLUP true} [get_ports IIC_SDA_EEPROM_0]
# set_property -dict {LOC G9  IOSTANDARD LVCMOS33 PULLUP true} [get_ports IIC_SCL_EEPROM_0]
# set_property -dict {LOC J15 IOSTANDARD LVCMOS33 PULLUP true} [get_ports IIC_SDA_EEPROM_1]
# set_property -dict {LOC J14 IOSTANDARD LVCMOS33 PULLUP true} [get_ports IIC_SCL_EEPROM_1]
#
# -- PCIe Gen3 x8 Reference Clock & GTY Lanes (Quads 224/225) --
# set_property -dict {LOC T7}  [get_ports pcie_mgt_clkp]
# set_property -dict {LOC T6}  [get_ports pcie_mgt_clkn]
# create_clock -name pcie_mgt_clk -period 10.000 [get_ports pcie_mgt_clkp]
# set_property -dict {LOC R5}  [get_ports pcie_tx0_p]
# set_property -dict {LOC R4}  [get_ports pcie_tx0_n]
# set_property -dict {LOC U5}  [get_ports pcie_tx1_p]
# set_property -dict {LOC U4}  [get_ports pcie_tx1_n]
# set_property -dict {LOC W5}  [get_ports pcie_tx2_p]
# set_property -dict {LOC W4}  [get_ports pcie_tx2_n]
# set_property -dict {LOC AA5} [get_ports pcie_tx3_p]
# set_property -dict {LOC AA4} [get_ports pcie_tx3_n]
# set_property -dict {LOC AC5} [get_ports pcie_tx4_p]
# set_property -dict {LOC AC4} [get_ports pcie_tx4_n]
# set_property -dict {LOC AD7} [get_ports pcie_tx5_p]
# set_property -dict {LOC AD6} [get_ports pcie_tx5_n]
# set_property -dict {LOC AE9} [get_ports pcie_tx6_p]
# set_property -dict {LOC AE8} [get_ports pcie_tx6_n]
# set_property -dict {LOC AF7} [get_ports pcie_tx7_p]
# set_property -dict {LOC AF6} [get_ports pcie_tx7_n]
# set_property -dict {LOC P2}  [get_ports pcie_rx0_p]
# set_property -dict {LOC P1}  [get_ports pcie_rx0_n]
# set_property -dict {LOC T2}  [get_ports pcie_rx1_p]
# set_property -dict {LOC T1}  [get_ports pcie_rx1_n]
# set_property -dict {LOC V2}  [get_ports pcie_rx2_p]
# set_property -dict {LOC V1}  [get_ports pcie_rx2_n]
# set_property -dict {LOC Y2}  [get_ports pcie_rx3_p]
# set_property -dict {LOC Y1}  [get_ports pcie_rx3_n]
# set_property -dict {LOC AB2} [get_ports pcie_rx4_p]
# set_property -dict {LOC AB1} [get_ports pcie_rx4_n]
# set_property -dict {LOC AD2} [get_ports pcie_rx5_p]
# set_property -dict {LOC AD1} [get_ports pcie_rx5_n]
# set_property -dict {LOC AE4} [get_ports pcie_rx6_p]
# set_property -dict {LOC AE3} [get_ports pcie_rx6_n]
# set_property -dict {LOC AF2} [get_ports pcie_rx7_p]
# set_property -dict {LOC AF1} [get_ports pcie_rx7_n]
#
# -- Extra J5 Header GPIO (HD Banks 86/87) --
# set_property -dict {LOC A14 IOSTANDARD LVCMOS33} [get_ports {gpio[0]}]
# set_property -dict {LOC E12 IOSTANDARD LVCMOS33} [get_ports {gpio[1]}]
# set_property -dict {LOC E13 IOSTANDARD LVCMOS33} [get_ports {gpio[2]}]
# set_property -dict {LOC F10 IOSTANDARD LVCMOS33} [get_ports {gpio[3]}]
# set_property -dict {LOC C9  IOSTANDARD LVCMOS33} [get_ports {gpio[4]}]
# set_property -dict {LOC D9  IOSTANDARD LVCMOS33} [get_ports {gpio[5]}]
