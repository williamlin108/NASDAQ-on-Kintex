`timescale 1ns / 1ps
/*
 * xxv_ethernet_0 stub: lint/simulation-only empty shell of the Vivado 2026.1 10G/25G
 * Ethernet Subsystem (10GBASE-R PCS/PMA-only, 2 cores) so main.sv lints with Verilator.
 * The port list matches the instance in main.sv (copied from V1's main.sv, which builds
 * against the real IP). Outputs are tied to 0: no clock runs, nothing is simulated.
 * Never add this file to the Vivado project; create_eth_ip.tcl generates the real IP.
 */

// A stub reads none of its inputs by design.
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

  assign gt_txp_out_0 = 1'b0;
  assign gt_txn_out_0 = 1'b0;
  assign gt_txp_out_1 = 1'b0;
  assign gt_txn_out_1 = 1'b0;
  assign gt_refclk_out = 1'b0;

  assign rx_clk_out_0                = 1'b0;
  assign tx_mii_clk_0                = 1'b0;
  assign user_rx_reset_0             = 1'b0;
  assign user_tx_reset_0             = 1'b0;
  assign rx_mii_d_0                  = 64'd0;
  assign rx_mii_c_0                  = 8'd0;
  assign rxrecclkout_0               = 1'b0;
  assign stat_rx_block_lock_0        = 1'b0;
  assign stat_rx_status_0            = 1'b0;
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
  assign gtpowergood_out_0           = 1'b0;

  assign rx_clk_out_1                = 1'b0;
  assign tx_mii_clk_1                = 1'b0;
  assign user_rx_reset_1             = 1'b0;
  assign user_tx_reset_1             = 1'b0;
  assign rx_mii_d_1                  = 64'd0;
  assign rx_mii_c_1                  = 8'd0;
  assign rxrecclkout_1               = 1'b0;
  assign stat_rx_block_lock_1        = 1'b0;
  assign stat_rx_status_1            = 1'b0;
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
  assign gtpowergood_out_1           = 1'b0;

endmodule
/* verilator lint_on UNUSEDSIGNAL */
