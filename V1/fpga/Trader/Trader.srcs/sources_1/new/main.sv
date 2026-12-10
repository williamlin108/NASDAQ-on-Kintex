`timescale 1ns / 1ps
/*
 * Top-level FPGA wrapper for the Alibaba Cloud AS02MC04 card (xcku3p-ffvb676-1-e).
 *
 * Operating modes:
 *   1. Full 10GbE SFP28 mode (`USE_XXV_ETH_IP` defined by scripts/create_eth_ip.tcl):
 *      Instantiates AMD/Xilinx Dual 10GBASE-R PCS/PMA (`xxv_ethernet_0`, license-free
 *      64-bit XGMII BASE-R mode on Quad 227) + two `eth_xgmii_axis_mac` cores +
 *      `hft_engine_top` (`HASH_IDX_W = 14`, 65,536-order UltraRAM book) at 156.25 MHz.
 *   2. Standalone synthesis / bring-up mode (`USE_XXV_ETH_IP` undefined, out-of-the-box):
 *      Clocks `hft_engine_top` (`HASH_IDX_W = 14`) from the 100 MHz LVDS oscillator
 *      and drives an LFSR BIST exerciser gated by `!IIC_SDA_SFP_1` (pulled high on PCB
 *      so live LEDs stay idle, while preventing Vivado dead-code stripping of URAM/BRAM).
 */

module main
  import hft_pkg::*;
#(
  parameter logic [15:0] CFG_STOCK_LOCATE  = 16'd1,
  parameter logic [63:0] CFG_TARGET_TICKER = 64'h4141_504C_2020_2020, // "AAPL    "
  parameter logic [31:0] CFG_BASE_PRICE    = DEFAULT_BASE_PX,
  parameter logic [15:0] CFG_ITCH_UDP_PORT = 16'd12345,
  parameter logic [47:0] CFG_LOCAL_MAC     = 48'h02_00_00_00_00_02,
  parameter logic [47:0] CFG_REMOTE_MAC    = 48'h1C_34_DA_72_C4_9F,   // ConnectX-4 Lx Port 1 MAC
  parameter logic [31:0] CFG_LOCAL_IP      = 32'h0A_00_01_02,         // 10.0.1.2 (matches itch-replay)
  parameter logic [31:0] CFG_REMOTE_IP     = 32'h0A_00_01_01,         // 10.0.1.1 (matches itch-replay)
  parameter logic [15:0] CFG_LOCAL_PORT    = 16'd4000,                // OUCH FPGA port
  parameter logic [15:0] CFG_REMOTE_PORT   = 16'd4001                 // OUCH Host port
) (
  // 100 MHz differential board clock (E18 / D18)
  input  logic diff_100mhz_clk_p,
  input  logic diff_100mhz_clk_n,

  // Active-low board reset (A9)
  input  logic pcie_perstn_rst,

`ifdef USE_XXV_ETH_IP
  // 156.25 MHz SFP28 GTY Quad 227 reference clock (K7 / K6)
  input  logic sfp_mgt_clk_p,
  input  logic sfp_mgt_clk_n,

  // SFP 1 10GBASE-R serial lanes (GTYE4_CHANNEL_X0Y15: Inbound ITCH)
  input  logic sfp_1_rxp,
  input  logic sfp_1_rxn,
  output logic sfp_1_txp,
  output logic sfp_1_txn,

  // SFP 2 10GBASE-R serial lanes (GTYE4_CHANNEL_X0Y14: Bidirectional OUCH)
  input  logic sfp_2_rxp,
  input  logic sfp_2_rxn,
  output logic sfp_2_txp,
  output logic sfp_2_txn,
`endif

  // User status LEDs (LVCMOS33, Bank 87)
  output logic GPIO_LED_R,
  output logic GPIO_LED_G,
  output logic GPIO_LED_H,
  output logic GPIO_LED_1,
  output logic GPIO_LED_2,
  output logic GPIO_LED_3,
  output logic GPIO_LED_4,

  // SFP 1 sideband & status (LVCMOS33)
  input  logic SFP_1_MOD_DEF_0,
  input  logic SFP_1_TX_FAULT,
  input  logic SFP_1_LOS,
  output logic SFP_1_LED,
  input  logic IIC_SDA_SFP_1,
  input  logic IIC_SCL_SFP_1,

  // SFP 2 sideband & status (LVCMOS33)
  input  logic SFP_2_MOD_DEF_0,
  input  logic SFP_2_TX_FAULT,
  input  logic SFP_2_LOS,
  output logic SFP_2_LED,
  input  logic IIC_SDA_SFP_2,
  input  logic IIC_SCL_SFP_2
);

  // ===========================================================================
  // 100 MHz Differential Input Buffer & Reset Synchronizer
  // ===========================================================================
  logic clk_100;

`ifdef VERILATOR
  assign clk_100 = diff_100mhz_clk_p;
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_clk_100_n = diff_100mhz_clk_n;
  /* verilator lint_on UNUSEDSIGNAL */
`else
  IBUFDS u_ibufds_clk100 (
    .I  (diff_100mhz_clk_p),
    .IB (diff_100mhz_clk_n),
    .O  (clk_100)
  );
`endif

  (* ASYNC_REG = "TRUE" *) logic rst_n_100_s0, rst_n_100_s1, rst_n_100;
  always_ff @(posedge clk_100 or negedge pcie_perstn_rst) begin
    if (!pcie_perstn_rst) begin
      rst_n_100_s0 <= 1'b0;
      rst_n_100_s1 <= 1'b0;
      rst_n_100    <= 1'b0;
    end else begin
      rst_n_100_s0 <= 1'b1;
      rst_n_100_s1 <= rst_n_100_s0;
      rst_n_100    <= rst_n_100_s1;
    end
  end

  // ===========================================================================
  // Core Clock, Reset & 10GbE / BIST AXI-Stream Multiplexing
  // ===========================================================================
  logic        core_clk;
  logic        core_rst_n;

  logic [63:0] itch_tdata;
  logic [7:0]  itch_tkeep;
  logic        itch_tvalid;
  logic        itch_tlast;
  logic        itch_tready;

  logic [63:0] ouch_rx_tdata;
  logic [7:0]  ouch_rx_tkeep;
  logic        ouch_rx_tvalid;
  logic        ouch_rx_tlast;
  logic        ouch_rx_tready;

  logic [63:0] ouch_tx_tdata;
  logic [7:0]  ouch_tx_tkeep;
  logic        ouch_tx_tvalid;
  logic        ouch_tx_tlast;
  logic        ouch_tx_tready;

  logic        pcs_sfp1_lock;
  logic        pcs_sfp2_lock;
  logic        mac_err_any;

  // Synchronize asynchronous SFP sideband inputs into core_clk domain
  (* ASYNC_REG = "TRUE" *) logic [9:0] sideband_meta, sideband_sync;
  always_ff @(posedge core_clk) begin
    if (!core_rst_n) begin
      sideband_meta <= 10'h3FF;
      sideband_sync <= 10'h3FF;
    end else begin
      sideband_meta <= {
        SFP_1_MOD_DEF_0, SFP_1_TX_FAULT, SFP_1_LOS, IIC_SDA_SFP_1, IIC_SCL_SFP_1,
        SFP_2_MOD_DEF_0, SFP_2_TX_FAULT, SFP_2_LOS, IIC_SDA_SFP_2, IIC_SCL_SFP_2
      };
      sideband_sync <= sideband_meta;
    end
  end

  wire sfp1_mod_abs  = sideband_sync[9];
  wire sfp1_tx_fault = sideband_sync[8];
  wire sfp1_los      = sideband_sync[7];
  wire iic_sda_sfp1  = sideband_sync[6];
  wire iic_scl_sfp1  = sideband_sync[5];
  wire sfp2_mod_abs  = sideband_sync[4];
  wire sfp2_tx_fault = sideband_sync[3];
  wire sfp2_los      = sideband_sync[2];
  wire iic_sda_sfp2  = sideband_sync[1];
  wire iic_scl_sfp2  = sideband_sync[0];

`ifdef USE_XXV_ETH_IP
  // ---------------------------------------------------------------------------
  // Dual 10GBASE-R PCS/PMA (Quad 227) + Dual XGMII Ethernet MACs @ 156.25 MHz
  // ---------------------------------------------------------------------------
  logic        tx_mii_clk_0;
  logic        tx_mii_clk_1;
  logic        rx_clk_out_0;
  logic        rx_clk_out_1;
  logic        gt_refclk_out;
  logic        user_tx_reset_0;
  logic        user_rx_reset_0;
  logic        user_tx_reset_1;
  logic        user_rx_reset_1;
  logic        stat_rx_block_lock_0;
  logic        stat_rx_status_0;
  logic        stat_rx_block_lock_1;
  logic        stat_rx_status_1;
  logic        gtpowergood_out_0;
  logic        gtpowergood_out_1;

  // Diagnostic PCS status outputs of xxv_ethernet_0 (Vivado 2026.1 port set); unused
  // today, kept as named nets so they can be marked for ILA debug.
  logic        rxrecclkout_0, rxrecclkout_1;
  logic        stat_rx_framing_err_valid_0, stat_rx_framing_err_0;
  logic        stat_rx_framing_err_valid_1, stat_rx_framing_err_1;
  logic        stat_rx_hi_ber_0, stat_rx_hi_ber_1;
  logic        stat_rx_valid_ctrl_code_0, stat_rx_valid_ctrl_code_1;
  logic        stat_rx_bad_code_0, stat_rx_bad_code_valid_0;
  logic        stat_rx_bad_code_1, stat_rx_bad_code_valid_1;
  logic        stat_rx_error_valid_0, stat_rx_error_valid_1;
  logic [7:0]  stat_rx_error_0, stat_rx_error_1;
  logic        stat_rx_fifo_error_0, stat_rx_fifo_error_1;
  logic        stat_rx_local_fault_0, stat_rx_local_fault_1;
  logic        stat_tx_local_fault_0, stat_tx_local_fault_1;

  logic [63:0] xgmii_txd_0, xgmii_rxd_0;
  logic [7:0]  xgmii_txc_0, xgmii_rxc_0;
  logic [63:0] xgmii_txd_1, xgmii_rxd_1;
  logic [7:0]  xgmii_txc_1, xgmii_rxc_1;

  assign core_clk = tx_mii_clk_0;

  (* ASYNC_REG = "TRUE" *) logic core_rst_s0, core_rst_s1, core_rst_s2;
  always_ff @(posedge core_clk) begin
    if (!rst_n_100 || user_tx_reset_0 || user_rx_reset_0) begin
      core_rst_s0 <= 1'b0;
      core_rst_s1 <= 1'b0;
      core_rst_s2 <= 1'b0;
    end else begin
      core_rst_s0 <= 1'b1;
      core_rst_s1 <= core_rst_s0;
      core_rst_s2 <= core_rst_s1;
    end
  end
  assign core_rst_n = core_rst_s2;

  (* ASYNC_REG = "TRUE" *) logic tx1_rst_s0, tx1_rst_s1, tx1_rst_n;
  always_ff @(posedge tx_mii_clk_1) begin
    if (!rst_n_100 || user_tx_reset_1) begin
      tx1_rst_s0 <= 1'b0;
      tx1_rst_s1 <= 1'b0;
      tx1_rst_n  <= 1'b0;
    end else begin
      tx1_rst_s0 <= 1'b1;
      tx1_rst_s1 <= tx1_rst_s0;
      tx1_rst_n  <= tx1_rst_s1;
    end
  end

  xxv_ethernet_0 u_xxv_eth (
    .gt_rxp_in_0                  (sfp_1_rxp),
    .gt_rxn_in_0                  (sfp_1_rxn),
    .gt_txp_out_0                 (sfp_1_txp),
    .gt_txn_out_0                 (sfp_1_txn),
    .gt_rxp_in_1                  (sfp_2_rxp),
    .gt_rxn_in_1                  (sfp_2_rxn),
    .gt_txp_out_1                 (sfp_2_txp),
    .gt_txn_out_1                 (sfp_2_txn),
    .gt_refclk_p                  (sfp_mgt_clk_p),
    .gt_refclk_n                  (sfp_mgt_clk_n),
    .gt_refclk_out                (gt_refclk_out),
    .dclk                         (clk_100),
    .sys_reset                    (!rst_n_100),

    // Channel 0 (SFP 1: Inbound MoldUDP64 / ITCH 5.0)
    .rx_core_clk_0                (core_clk),
    .rx_reset_0                   (1'b0),
    .tx_reset_0                   (1'b0),
    .rx_clk_out_0                 (rx_clk_out_0),
    .tx_mii_clk_0                 (tx_mii_clk_0),
    .user_rx_reset_0              (user_rx_reset_0),
    .user_tx_reset_0              (user_tx_reset_0),
    .gt_loopback_in_0             (3'b000),
    .qpllreset_in_0               (1'b0),
    .tx_mii_d_0                   (xgmii_txd_0),
    .tx_mii_c_0                   (xgmii_txc_0),
    .rx_mii_d_0                   (xgmii_rxd_0),
    .rx_mii_c_0                   (xgmii_rxc_0),
    .ctl_tx_test_pattern_0        (1'b0),
    .ctl_rx_test_pattern_0        (1'b0),
    .ctl_tx_test_pattern_enable_0 (1'b0),
    .ctl_tx_test_pattern_select_0 (1'b0),
    .ctl_tx_data_pattern_select_0 (1'b0),
    .ctl_tx_test_pattern_seed_a_0 (58'd0),
    .ctl_tx_test_pattern_seed_b_0 (58'd0),
    .ctl_rx_test_pattern_enable_0 (1'b0),
    .ctl_rx_data_pattern_select_0 (1'b0),
    .ctl_rx_prbs31_test_pattern_enable_0 (1'b0),
    .ctl_tx_prbs31_test_pattern_enable_0 (1'b0),
    .ctl_rx_wdt_disable_0         (1'b0),
    .gtwiz_reset_tx_datapath_0    (1'b0),
    .gtwiz_reset_rx_datapath_0    (1'b0),
    // 3'b101 = TX/RXPROGDIVCLK; the IP example design says this must not be changed.
    .txoutclksel_in_0             (3'b101),
    .rxoutclksel_in_0             (3'b101),
    .rxrecclkout_0                (rxrecclkout_0),
    .stat_rx_block_lock_0         (stat_rx_block_lock_0),
    .stat_rx_status_0             (stat_rx_status_0),
    .stat_rx_framing_err_valid_0  (stat_rx_framing_err_valid_0),
    .stat_rx_framing_err_0        (stat_rx_framing_err_0),
    .stat_rx_hi_ber_0             (stat_rx_hi_ber_0),
    .stat_rx_valid_ctrl_code_0    (stat_rx_valid_ctrl_code_0),
    .stat_rx_bad_code_0           (stat_rx_bad_code_0),
    .stat_rx_bad_code_valid_0     (stat_rx_bad_code_valid_0),
    .stat_rx_error_valid_0        (stat_rx_error_valid_0),
    .stat_rx_error_0              (stat_rx_error_0),
    .stat_rx_fifo_error_0         (stat_rx_fifo_error_0),
    .stat_rx_local_fault_0        (stat_rx_local_fault_0),
    .stat_tx_local_fault_0        (stat_tx_local_fault_0),
    .gtpowergood_out_0            (gtpowergood_out_0),

    // Channel 1 (SFP 2: Bidirectional SoupBinTCP / OUCH 4.2)
    .rx_core_clk_1                (core_clk),
    .rx_reset_1                   (1'b0),
    .tx_reset_1                   (1'b0),
    .rx_clk_out_1                 (rx_clk_out_1),
    .tx_mii_clk_1                 (tx_mii_clk_1),
    .user_rx_reset_1              (user_rx_reset_1),
    .user_tx_reset_1              (user_tx_reset_1),
    .gt_loopback_in_1             (3'b000),
    .tx_mii_d_1                   (xgmii_txd_1),
    .tx_mii_c_1                   (xgmii_txc_1),
    .rx_mii_d_1                   (xgmii_rxd_1),
    .rx_mii_c_1                   (xgmii_rxc_1),
    .ctl_tx_test_pattern_1        (1'b0),
    .ctl_rx_test_pattern_1        (1'b0),
    .ctl_tx_test_pattern_enable_1 (1'b0),
    .ctl_tx_test_pattern_select_1 (1'b0),
    .ctl_tx_data_pattern_select_1 (1'b0),
    .ctl_tx_test_pattern_seed_a_1 (58'd0),
    .ctl_tx_test_pattern_seed_b_1 (58'd0),
    .ctl_rx_test_pattern_enable_1 (1'b0),
    .ctl_rx_data_pattern_select_1 (1'b0),
    .ctl_rx_prbs31_test_pattern_enable_1 (1'b0),
    .ctl_tx_prbs31_test_pattern_enable_1 (1'b0),
    .ctl_rx_wdt_disable_1         (1'b0),
    .gtwiz_reset_tx_datapath_1    (1'b0),
    .gtwiz_reset_rx_datapath_1    (1'b0),
    .txoutclksel_in_1             (3'b101),
    .rxoutclksel_in_1             (3'b101),
    .rxrecclkout_1                (rxrecclkout_1),
    .stat_rx_block_lock_1         (stat_rx_block_lock_1),
    .stat_rx_status_1             (stat_rx_status_1),
    .stat_rx_framing_err_valid_1  (stat_rx_framing_err_valid_1),
    .stat_rx_framing_err_1        (stat_rx_framing_err_1),
    .stat_rx_hi_ber_1             (stat_rx_hi_ber_1),
    .stat_rx_valid_ctrl_code_1    (stat_rx_valid_ctrl_code_1),
    .stat_rx_bad_code_1           (stat_rx_bad_code_1),
    .stat_rx_bad_code_valid_1     (stat_rx_bad_code_valid_1),
    .stat_rx_error_valid_1        (stat_rx_error_valid_1),
    .stat_rx_error_1              (stat_rx_error_1),
    .stat_rx_fifo_error_1         (stat_rx_fifo_error_1),
    .stat_rx_local_fault_1        (stat_rx_local_fault_1),
    .stat_tx_local_fault_1        (stat_tx_local_fault_1),
    .gtpowergood_out_1            (gtpowergood_out_1)
  );

  logic sfp1_tuser_unused, sfp1_tx_ready_unused, sfp1_good_unused, sfp1_crc_err;
  eth_xgmii_axis_mac u_mac_sfp1 (
    .rx_clk           (core_clk),
    .rx_rst_n         (core_rst_n),
    .tx_clk           (core_clk),
    .tx_rst_n         (core_rst_n),
    .xgmii_rxd        (xgmii_rxd_0),
    .xgmii_rxc        (xgmii_rxc_0),
    .xgmii_txd        (xgmii_txd_0),
    .xgmii_txc        (xgmii_txc_0),
    .m_axis_rx_tdata  (itch_tdata),
    .m_axis_rx_tkeep  (itch_tkeep),
    .m_axis_rx_tvalid (itch_tvalid),
    .m_axis_rx_tlast  (itch_tlast),
    .m_axis_rx_tuser  (sfp1_tuser_unused),
    .s_axis_tx_tdata  (64'd0),
    .s_axis_tx_tkeep  (8'h00),
    .s_axis_tx_tvalid (1'b0),
    .s_axis_tx_tlast  (1'b0),
    .s_axis_tx_tready (sfp1_tx_ready_unused),
    .rx_good_frame_o  (sfp1_good_unused),
    .rx_crc_error_o   (sfp1_crc_err)
  );

  // 32-deep Gray-code dual-clock packet CDC FIFO: core_clk -> tx_mii_clk_1
  // Commits write pointer on tlast so u_mac_sfp2 always sees contiguous beats.
  logic [72:0] cdc_mem [0:31];
  logic [5:0]  wr_ptr_bin, wr_commit_bin, wr_commit_gray;
  logic [5:0]  rd_ptr_bin, rd_ptr_gray;
  (* ASYNC_REG = "TRUE" *) logic [5:0] wr_gray_s1, wr_gray_s2;
  (* ASYNC_REG = "TRUE" *) logic [5:0] rd_gray_s1, rd_gray_s2;

  function automatic logic [5:0] bin2gray6(input logic [5:0] b);
    return (b >> 1) ^ b;
  endfunction

  function automatic logic [5:0] gray2bin6(input logic [5:0] g);
    logic [5:0] b;
    b[5] = g[5];
    for (int i = 4; i >= 0; i--) b[i] = b[i+1] ^ g[i];
    return b;
  endfunction

  wire [5:0] rd_bin_in_wr = gray2bin6(rd_gray_s2);
  assign ouch_tx_tready = ((wr_ptr_bin - rd_bin_in_wr) < 6'd28);

  always_ff @(posedge core_clk) begin
    if (!core_rst_n) begin
      wr_ptr_bin     <= 6'd0;
      wr_commit_bin  <= 6'd0;
      wr_commit_gray <= 6'd0;
      rd_gray_s1     <= 6'd0;
      rd_gray_s2     <= 6'd0;
    end else begin
      rd_gray_s1 <= rd_ptr_gray;
      rd_gray_s2 <= rd_gray_s1;
      if (ouch_tx_tvalid && ouch_tx_tready) begin
        logic [5:0] nxt_wr;
        nxt_wr = wr_ptr_bin + 6'd1;
        cdc_mem[wr_ptr_bin[4:0]] <= {ouch_tx_tlast, ouch_tx_tkeep, ouch_tx_tdata};
        wr_ptr_bin <= nxt_wr;
        if (ouch_tx_tlast) begin
          wr_commit_bin  <= nxt_wr;
          wr_commit_gray <= bin2gray6(nxt_wr);
        end
      end
    end
  end

  logic [63:0] sfp2_tx_tdata;
  logic [7:0]  sfp2_tx_tkeep;
  logic        sfp2_tx_tvalid;
  logic        sfp2_tx_tlast;
  logic        sfp2_tx_tready;

  wire [5:0] wr_commit_in_rd = gray2bin6(wr_gray_s2);
  wire       cdc_rd_avail    = (rd_ptr_bin != wr_commit_in_rd);

  always_ff @(posedge tx_mii_clk_1) begin
    if (!tx1_rst_n) begin
      rd_ptr_bin     <= 6'd0;
      rd_ptr_gray    <= 6'd0;
      wr_gray_s1     <= 6'd0;
      wr_gray_s2     <= 6'd0;
      sfp2_tx_tvalid <= 1'b0;
      sfp2_tx_tlast  <= 1'b0;
      sfp2_tx_tkeep  <= 8'h00;
      sfp2_tx_tdata  <= 64'd0;
    end else begin
      wr_gray_s1 <= wr_commit_gray;
      wr_gray_s2 <= wr_gray_s1;
      if (!sfp2_tx_tvalid || sfp2_tx_tready) begin
        if (cdc_rd_avail) begin
          logic [5:0]  nxt_rd;
          logic [72:0] word_rd;
          nxt_rd  = rd_ptr_bin + 6'd1;
          word_rd = cdc_mem[rd_ptr_bin[4:0]];
          sfp2_tx_tdata  <= word_rd[63:0];
          sfp2_tx_tkeep  <= word_rd[71:64];
          sfp2_tx_tlast  <= word_rd[72];
          sfp2_tx_tvalid <= 1'b1;
          rd_ptr_bin     <= nxt_rd;
          rd_ptr_gray    <= bin2gray6(nxt_rd);
        end else begin
          sfp2_tx_tvalid <= 1'b0;
          sfp2_tx_tlast  <= 1'b0;
        end
      end
    end
  end

  logic sfp2_tuser_unused, sfp2_good_unused, sfp2_crc_err;
  eth_xgmii_axis_mac u_mac_sfp2 (
    .rx_clk           (core_clk),
    .rx_rst_n         (core_rst_n),
    .tx_clk           (tx_mii_clk_1),
    .tx_rst_n         (tx1_rst_n),
    .xgmii_rxd        (xgmii_rxd_1),
    .xgmii_rxc        (xgmii_rxc_1),
    .xgmii_txd        (xgmii_txd_1),
    .xgmii_txc        (xgmii_txc_1),
    .m_axis_rx_tdata  (ouch_rx_tdata),
    .m_axis_rx_tkeep  (ouch_rx_tkeep),
    .m_axis_rx_tvalid (ouch_rx_tvalid),
    .m_axis_rx_tlast  (ouch_rx_tlast),
    .m_axis_rx_tuser  (sfp2_tuser_unused),
    .s_axis_tx_tdata  (sfp2_tx_tdata),
    .s_axis_tx_tkeep  (sfp2_tx_tkeep),
    .s_axis_tx_tvalid (sfp2_tx_tvalid),
    .s_axis_tx_tlast  (sfp2_tx_tlast),
    .s_axis_tx_tready (sfp2_tx_tready),
    .rx_good_frame_o  (sfp2_good_unused),
    .rx_crc_error_o   (sfp2_crc_err)
  );

  assign pcs_sfp1_lock = stat_rx_block_lock_0 && stat_rx_status_0;
  assign pcs_sfp2_lock = stat_rx_block_lock_1 && stat_rx_status_1;
  assign mac_err_any   = sfp1_crc_err || sfp2_crc_err;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_xxv_sigs = &{
    1'b0, gt_refclk_out, rx_clk_out_0, rx_clk_out_1, user_rx_reset_1,
    gtpowergood_out_0, gtpowergood_out_1,
    sfp1_tuser_unused, sfp1_tx_ready_unused, sfp1_good_unused,
    sfp2_tuser_unused, sfp2_good_unused, wr_commit_bin,
    rxrecclkout_0, rxrecclkout_1,
    stat_rx_framing_err_valid_0, stat_rx_framing_err_0,
    stat_rx_framing_err_valid_1, stat_rx_framing_err_1,
    stat_rx_hi_ber_0, stat_rx_hi_ber_1,
    stat_rx_valid_ctrl_code_0, stat_rx_valid_ctrl_code_1,
    stat_rx_bad_code_0, stat_rx_bad_code_valid_0,
    stat_rx_bad_code_1, stat_rx_bad_code_valid_1,
    stat_rx_error_valid_0, stat_rx_error_valid_1,
    stat_rx_error_0, stat_rx_error_1,
    stat_rx_fifo_error_0, stat_rx_fifo_error_1,
    stat_rx_local_fault_0, stat_rx_local_fault_1,
    stat_tx_local_fault_0, stat_tx_local_fault_1
  };
  /* verilator lint_on UNUSEDSIGNAL */

`else
  // ---------------------------------------------------------------------------
  // Standalone Bring-Up & Synthesis Exerciser Mode (before create_eth_ip.tcl)
  //   - Clocked by clk_100 (100 MHz).
  //   - Gated by !IIC_SDA_SFP_1 (pulled high on PCB => idle tvalid=0 on live
  //     hardware, while keeping all 64K-order URAMs, BRAMs, and FSM paths live
  //     during standalone Vivado synthesis and static timing analysis).
  // ---------------------------------------------------------------------------
  assign core_clk      = clk_100;
  assign core_rst_n    = rst_n_100;
  assign pcs_sfp1_lock = 1'b1;
  assign pcs_sfp2_lock = 1'b1;
  assign mac_err_any   = 1'b0;

  wire bist_en = !iic_sda_sfp1;
  logic [63:0] bist_lfsr;

  always_ff @(posedge core_clk) begin
    if (!core_rst_n) begin
      bist_lfsr <= 64'hACE1_2468_1357_9BDF;
    end else if (bist_en) begin
      logic fb;
      fb = bist_lfsr[63] ^ bist_lfsr[62] ^ bist_lfsr[60] ^ bist_lfsr[59] ^
           iic_scl_sfp1 ^ iic_sda_sfp2 ^ iic_scl_sfp2;
      bist_lfsr <= {bist_lfsr[62:0], fb};
    end
  end

  assign itch_tdata     = bist_lfsr;
  assign itch_tkeep     = bist_lfsr[7:0] | 8'h01;
  assign itch_tvalid    = bist_en && bist_lfsr[8];
  assign itch_tlast     = bist_lfsr[9];

  assign ouch_rx_tdata  = {bist_lfsr[31:0], bist_lfsr[63:32]};
  assign ouch_rx_tkeep  = bist_lfsr[15:8] | 8'h01;
  assign ouch_rx_tvalid = bist_en && bist_lfsr[16];
  assign ouch_rx_tlast  = bist_lfsr[17];

  assign ouch_tx_tready = (!bist_en) || bist_lfsr[18];
`endif

  // ===========================================================================
  // HFT Engine Core (Full 65,536-Order XCKU3P UltraRAM Configuration)
  // ===========================================================================
  trader_state_e      engine_state;
  logic signed [31:0] position_shares;
  logic [31:0]        trades_won;
  logic [31:0]        trades_scratched;
  logic [31:0]        trades_stopped;
  logic [15:0]        active_locate;
  logic               trading_halted;
  logic               seq_gap_detected;
  logic               tcp_established;
  logic [31:0]        rx_msg_count;

  wire sfp1_ok = (!sfp1_mod_abs) && (!sfp1_los) && (!sfp1_tx_fault) && pcs_sfp1_lock;
  wire sfp2_ok = (!sfp2_mod_abs) && (!sfp2_los) && (!sfp2_tx_fault) && pcs_sfp2_lock;

  hft_engine_top #(
    .HASH_IDX_W   (14), // 4 ways x 16,384 buckets = 65,536 orders in XCKU3P UltraRAM
    .BUCKET_SHIFT (16)
  ) u_hft_engine (
    .clk                   (core_clk),
    .rst_n                 (core_rst_n),
    .trading_enable_i      (1'b1),
    .cfg_replay_mode_i     (1'b1),
    .cfg_stock_locate_i    (CFG_STOCK_LOCATE),
    .cfg_target_ticker_i   (CFG_TARGET_TICKER),
    .cfg_base_price_i      (CFG_BASE_PRICE),
    .cfg_itch_udp_port_i   (CFG_ITCH_UDP_PORT),
    .cfg_local_mac_i       (CFG_LOCAL_MAC),
    .cfg_remote_mac_i      (CFG_REMOTE_MAC),
    .cfg_local_ip_i        (CFG_LOCAL_IP),
    .cfg_remote_ip_i       (CFG_REMOTE_IP),
    .cfg_local_port_i      (CFG_LOCAL_PORT),
    .cfg_remote_port_i     (CFG_REMOTE_PORT),
    .s_axis_itch_tdata     (itch_tdata),
    .s_axis_itch_tkeep     (itch_tkeep),
    .s_axis_itch_tvalid    (itch_tvalid),
    .s_axis_itch_tlast     (itch_tlast),
    .s_axis_itch_tready    (itch_tready),
    .s_axis_ouch_rx_tdata  (ouch_rx_tdata),
    .s_axis_ouch_rx_tkeep  (ouch_rx_tkeep),
    .s_axis_ouch_rx_tvalid (ouch_rx_tvalid),
    .s_axis_ouch_rx_tlast  (ouch_rx_tlast),
    .s_axis_ouch_rx_tready (ouch_rx_tready),
    .m_axis_ouch_tx_tdata  (ouch_tx_tdata),
    .m_axis_ouch_tx_tkeep  (ouch_tx_tkeep),
    .m_axis_ouch_tx_tvalid (ouch_tx_tvalid),
    .m_axis_ouch_tx_tlast  (ouch_tx_tlast),
    .m_axis_ouch_tx_tready (ouch_tx_tready),
    .state_o               (engine_state),
    .position_shares_o     (position_shares),
    .trades_won_o          (trades_won),
    .trades_scratched_o    (trades_scratched),
    .trades_stopped_o      (trades_stopped),
    .active_locate_o       (active_locate),
    .trading_halted_o      (trading_halted),
    .seq_gap_detected_o    (seq_gap_detected),
    .tcp_established_o     (tcp_established),
    .rx_msg_count_o        (rx_msg_count)
  );

  // ===========================================================================
  // Heartbeat, BIST Digest Sink & Board LED Telemetry
  // ===========================================================================
  logic [26:0] hb_cnt;
  logic        mac_err_sticky;
  logic        bist_digest_q;

  wire bist_active = !iic_sda_sfp1;
  wire diag_xor    = (^ouch_tx_tdata) ^ (^ouch_tx_tkeep) ^ ouch_tx_tvalid ^ ouch_tx_tlast ^
                     itch_tready ^ ouch_rx_tready ^ (^position_shares) ^ (^active_locate) ^
                     iic_scl_sfp1 ^ iic_sda_sfp2 ^ iic_scl_sfp2;

  always_ff @(posedge core_clk) begin
    if (!core_rst_n) begin
      hb_cnt         <= 27'd0;
      mac_err_sticky <= 1'b0;
      bist_digest_q  <= 1'b0;
    end else begin
      hb_cnt <= hb_cnt + 27'd1;
      if (mac_err_any) begin
        mac_err_sticky <= 1'b1;
      end
      if (bist_active) begin
        bist_digest_q <= bist_digest_q ^ diag_xor;
      end
    end
  end

  wire sfp_fault_any = sfp1_tx_fault || sfp2_tx_fault || mac_err_sticky;

  always_ff @(posedge core_clk) begin
    if (!core_rst_n) begin
      GPIO_LED_H <= 1'b0;
      GPIO_LED_G <= 1'b0;
      GPIO_LED_R <= 1'b1;
      GPIO_LED_1 <= 1'b0;
      GPIO_LED_2 <= 1'b0;
      GPIO_LED_3 <= 1'b0;
      GPIO_LED_4 <= 1'b0;
      SFP_1_LED  <= 1'b0;
      SFP_2_LED  <= 1'b0;
    end else begin
      GPIO_LED_H <= hb_cnt[26];
      GPIO_LED_G <= (!trading_halted) && (!sfp_fault_any);
      GPIO_LED_R <= trading_halted || seq_gap_detected || (trades_stopped != 32'd0) || sfp_fault_any;
      GPIO_LED_1 <= (rx_msg_count != 32'd0);
      GPIO_LED_2 <= tcp_established || ((engine_state != FSM_IDLE) && (engine_state != FSM_HALTED));
      GPIO_LED_3 <= (trades_won != 32'd0);
      GPIO_LED_4 <= (trades_scratched != 32'd0);
      SFP_1_LED  <= sfp1_ok;
      SFP_2_LED  <= sfp2_ok ^ (bist_active && bist_digest_q);
    end
  end

endmodule
