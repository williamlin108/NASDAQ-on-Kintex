`timescale 1ns / 1ps
/*
 * xxv_ethernet_0 model for the virtual FPGA (fpga/sim/vfpga): same ports as the Vivado
 * 10G/25G Ethernet Subsystem instance in main.sv, but instead of serial lanes it hands the
 * XGMII words of both channels to C++ (vfpga.cpp) once per clock, which bridges them to
 * Linux TAP interfaces. It also makes the 156.25 MHz user clock and a short reset.
 * Simulation only (Verilator --timing); never add it to the Vivado project. The port list
 * is a copy of tb/stubs/xxv_ethernet_0.sv: if the IP ports change, change both.
 */

// The model reads only the clocks it makes and the TX XGMII lanes.
/* verilator lint_off UNUSEDSIGNAL */
module xxv_ethernet_0 (
  input  logic        gt_rxp_in_0,
  input  logic        gt_rxn_in_0,
  output logic        gt_txp_out_0,
  output logic        gt_txn_out_0,
  input  logic        gt_rxp_in_1,
  input  logic        gt_rxn_in_1,
  output logic        gt_txp_out_1,
  output logic        gt_txn_out_1,
  input  logic        gt_refclk_p,
  input  logic        gt_refclk_n,
  output logic        gt_refclk_out,
  input  logic        dclk,
  input  logic        sys_reset,

  // Channel 0
  input  logic        rx_core_clk_0,
  input  logic        rx_reset_0,
  input  logic        tx_reset_0,
  output logic        rx_clk_out_0,
  output logic        tx_mii_clk_0,
  output logic        user_rx_reset_0,
  output logic        user_tx_reset_0,
  input  logic [2:0]  gt_loopback_in_0,
  input  logic        qpllreset_in_0,
  input  logic [63:0] tx_mii_d_0,
  input  logic [7:0]  tx_mii_c_0,
  output logic [63:0] rx_mii_d_0,
  output logic [7:0]  rx_mii_c_0,
  input  logic        ctl_tx_test_pattern_0,
  input  logic        ctl_rx_test_pattern_0,
  input  logic        ctl_tx_test_pattern_enable_0,
  input  logic        ctl_tx_test_pattern_select_0,
  input  logic        ctl_tx_data_pattern_select_0,
  input  logic [57:0] ctl_tx_test_pattern_seed_a_0,
  input  logic [57:0] ctl_tx_test_pattern_seed_b_0,
  input  logic        ctl_rx_test_pattern_enable_0,
  input  logic        ctl_rx_data_pattern_select_0,
  input  logic        ctl_rx_prbs31_test_pattern_enable_0,
  input  logic        ctl_tx_prbs31_test_pattern_enable_0,
  input  logic        ctl_rx_wdt_disable_0,
  input  logic        gtwiz_reset_tx_datapath_0,
  input  logic        gtwiz_reset_rx_datapath_0,
  input  logic [2:0]  txoutclksel_in_0,
  input  logic [2:0]  rxoutclksel_in_0,
  output logic        rxrecclkout_0,
  output logic        stat_rx_block_lock_0,
  output logic        stat_rx_status_0,
  output logic        stat_rx_framing_err_valid_0,
  output logic        stat_rx_framing_err_0,
  output logic        stat_rx_hi_ber_0,
  output logic        stat_rx_valid_ctrl_code_0,
  output logic        stat_rx_bad_code_0,
  output logic        stat_rx_bad_code_valid_0,
  output logic        stat_rx_error_valid_0,
  output logic [7:0]  stat_rx_error_0,
  output logic        stat_rx_fifo_error_0,
  output logic        stat_rx_local_fault_0,
  output logic        stat_tx_local_fault_0,
  output logic        gtpowergood_out_0,

  // Channel 1
  input  logic        rx_core_clk_1,
  input  logic        rx_reset_1,
  input  logic        tx_reset_1,
  output logic        rx_clk_out_1,
  output logic        tx_mii_clk_1,
  output logic        user_rx_reset_1,
  output logic        user_tx_reset_1,
  input  logic [2:0]  gt_loopback_in_1,
  input  logic [63:0] tx_mii_d_1,
  input  logic [7:0]  tx_mii_c_1,
  output logic [63:0] rx_mii_d_1,
  output logic [7:0]  rx_mii_c_1,
  input  logic        ctl_tx_test_pattern_1,
  input  logic        ctl_rx_test_pattern_1,
  input  logic        ctl_tx_test_pattern_enable_1,
  input  logic        ctl_tx_test_pattern_select_1,
  input  logic        ctl_tx_data_pattern_select_1,
  input  logic [57:0] ctl_tx_test_pattern_seed_a_1,
  input  logic [57:0] ctl_tx_test_pattern_seed_b_1,
  input  logic        ctl_rx_test_pattern_enable_1,
  input  logic        ctl_rx_data_pattern_select_1,
  input  logic        ctl_rx_prbs31_test_pattern_enable_1,
  input  logic        ctl_tx_prbs31_test_pattern_enable_1,
  input  logic        ctl_rx_wdt_disable_1,
  input  logic        gtwiz_reset_tx_datapath_1,
  input  logic        gtwiz_reset_rx_datapath_1,
  input  logic [2:0]  txoutclksel_in_1,
  input  logic [2:0]  rxoutclksel_in_1,
  output logic        rxrecclkout_1,
  output logic        stat_rx_block_lock_1,
  output logic        stat_rx_status_1,
  output logic        stat_rx_framing_err_valid_1,
  output logic        stat_rx_framing_err_1,
  output logic        stat_rx_hi_ber_1,
  output logic        stat_rx_valid_ctrl_code_1,
  output logic        stat_rx_bad_code_1,
  output logic        stat_rx_bad_code_valid_1,
  output logic        stat_rx_error_valid_1,
  output logic [7:0]  stat_rx_error_1,
  output logic        stat_rx_fifo_error_1,
  output logic        stat_rx_local_fault_1,
  output logic        stat_tx_local_fault_1,
  output logic        gtpowergood_out_1
);

  import "DPI-C" function void vfpga_rx_word(input int port, output longint d, output byte c);
  import "DPI-C" function void vfpga_tx_word(input int port, input longint d, input byte c);

  // 156.25 MHz, both channels on one clock (the real IP has two of the same frequency)
  logic clk = 1'b0;
  initial forever #3.2 clk = ~clk;

  // the IP's user resets stay high for a few cycles after start-up
  logic [4:0] rst_cnt = '0;
  logic       rst_busy;
  assign rst_busy = ~&rst_cnt;
  always @(posedge clk) if (rst_busy) rst_cnt <= rst_cnt + 1'b1;

  logic [63:0] rxd0 = {8{8'h07}}, rxd1 = {8{8'h07}};
  logic [7:0]  rxc0 = 8'hFF,      rxc1 = 8'hFF;
  longint      d0, d1;
  byte         c0, c1;

  // one XGMII word per clock in each direction, through the C++ bridge
  always @(posedge clk) begin
    vfpga_rx_word(0, d0, c0);
    vfpga_rx_word(1, d1, c1);
    vfpga_tx_word(1, longint'(tx_mii_d_1), byte'(tx_mii_c_1));
    rxd0 <= 64'(d0);
    rxc0 <= 8'(c0);
    rxd1 <= 64'(d1);
    rxc1 <= 8'(c1);
  end

  assign gt_txp_out_0 = 1'b0;
  assign gt_txn_out_0 = 1'b0;
  assign gt_txp_out_1 = 1'b0;
  assign gt_txn_out_1 = 1'b0;
  assign gt_refclk_out = 1'b0;

  assign rx_clk_out_0                = clk;
  assign tx_mii_clk_0                = clk;
  assign rxrecclkout_0               = clk;
  assign user_rx_reset_0             = rst_busy;
  assign user_tx_reset_0             = rst_busy;
  assign rx_mii_d_0                  = rxd0;
  assign rx_mii_c_0                  = rxc0;
  assign stat_rx_block_lock_0        = 1'b1;
  assign stat_rx_status_0            = 1'b1;
  assign stat_rx_framing_err_valid_0 = 1'b0;
  assign stat_rx_framing_err_0       = 1'b0;
  assign stat_rx_hi_ber_0            = 1'b0;
  assign stat_rx_valid_ctrl_code_0   = 1'b0;
  assign stat_rx_bad_code_0          = 1'b0;
  assign stat_rx_bad_code_valid_0    = 1'b0;
  assign stat_rx_error_valid_0       = 1'b0;
  assign stat_rx_error_0             = 8'd0;
  assign stat_rx_fifo_error_0        = 1'b0;
  assign stat_rx_local_fault_0       = 1'b0;
  assign stat_tx_local_fault_0       = 1'b0;
  assign gtpowergood_out_0           = 1'b1;

  assign rx_clk_out_1                = clk;
  assign tx_mii_clk_1                = clk;
  assign rxrecclkout_1               = clk;
  assign user_rx_reset_1             = rst_busy;
  assign user_tx_reset_1             = rst_busy;
  assign rx_mii_d_1                  = rxd1;
  assign rx_mii_c_1                  = rxc1;
  assign stat_rx_block_lock_1        = 1'b1;
  assign stat_rx_status_1            = 1'b1;
  assign stat_rx_framing_err_valid_1 = 1'b0;
  assign stat_rx_framing_err_1       = 1'b0;
  assign stat_rx_hi_ber_1            = 1'b0;
  assign stat_rx_valid_ctrl_code_1   = 1'b0;
  assign stat_rx_bad_code_1          = 1'b0;
  assign stat_rx_bad_code_valid_1    = 1'b0;
  assign stat_rx_error_valid_1       = 1'b0;
  assign stat_rx_error_1             = 8'd0;
  assign stat_rx_fifo_error_1        = 1'b0;
  assign stat_rx_local_fault_1       = 1'b0;
  assign stat_tx_local_fault_1       = 1'b0;
  assign gtpowergood_out_1           = 1'b1;

endmodule
/* verilator lint_on UNUSEDSIGNAL */
