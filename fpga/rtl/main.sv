`timescale 1ns / 1ps
/*
 * main: top level for the Alibaba Cloud AS02MC04 card (xcku3p-ffvb676-1-e).
 *
 * Hardware build: receive the replayed ITCH feed on SFP 1, run the tracker, and talk to
 * the host's exchange over SFP 2 (protocol: docs/protocol.md). Trading stays off until it
 * is switched on by the host (control frame) or the VIO.
 *
 *   SFP 1 -> xxv_ethernet_0 port 0 -> eth_rx_mac -> udp_mold_parser -> tracker_core
 *   SFP 2 -> xxv_ethernet_0 port 1 -> eth_rx_mac -> sfp2_rx -> OUCH events, control
 *   tracker_core -> sfp2_tx (OUCH orders, telemetry) -> sfp2_tx_cdc -> port 1 TX
 *
 * Clocking: every user flip-flop runs on clk = the IP's tx_mii_clk_0 (156.25 MHz), which
 * also drives the IP's rx_core_clk_0 and rx_core_clk_1. The one crossing outside the IP is
 * SFP 2's transmit path: port 1's TX MII runs on tx_mii_clk_1 (same frequency, other phase),
 * reached through the XPM async FIFO in sfp2_tx_cdc. The 100 MHz oscillator feeds only the
 * IP's dclk.
 *
 * Reset: one synchronous active-high rst for the tracker, from the VIO's probe_out0, the
 * host's RESET control frame, or a short power-up counter. The SFP 2 link logic (learned
 * host address, frame builder) uses rst_link, the power-up part only, so a RESET from the
 * host does not cut its own link. The IP itself is reset by the board's PCIe PERST#.
 *
 * Board port names match fpga/alibaba_cloud_fpga.xdc.
 */

module main
  import tracker_pkg::*;
#(
  // Defaults match the real-data replay (2019-12-30 QQQ, tb/data/20191230_QQQ.itch).
  parameter logic [63:0] SYMBOL     = "QQQ     ",
  // Our choice: $207.00 centres the 1024-tick ($10.24) table on the replay day's
  // prices (0.1st..99.9th percentile of adds is $211.20..$213.69). Set it about $5
  // below the opening price of whatever day is replayed.
  parameter logic [31:0] OPEN_PRICE = 32'd2_070_000,
  // Strategy timing (tracker_core defaults). The virtual FPGA overrides them with the
  // testbench's QQQ values (34, 2) because BX trades QQQ only every few seconds.
  parameter int          INTERVAL_SHIFT = 20,
  parameter logic [31:0] FILL_K         = 4,
  parameter logic [15:0] UDP_PORT   = 16'd12345,
  // SFP 2 addresses (docs/protocol.md). The host's address is learned, not set here.
  parameter logic [47:0] FPGA_MAC   = 48'h02_00_00_4B_55_33,   // locally administered
  parameter logic [31:0] FPGA_IP    = 32'hC0A8_0A02             // 192.168.10.2
) (
  // 100 MHz differential board clock (E18 / D18): IP dclk only
  input  logic diff_100mhz_clk_p,
  input  logic diff_100mhz_clk_n,

  // Active-low board reset (A9): resets the Ethernet IP only
  input  logic pcie_perstn_rst,

  // 156.25 MHz SFP28 GTY Quad 227 reference clock (K7 / K6)
  input  logic sfp_mgt_clk_p,
  input  logic sfp_mgt_clk_n,

  // SFP 1 10GBASE-R serial lanes (GTYE4_CHANNEL_X0Y15: inbound ITCH)
  input  logic sfp_1_rxp,
  input  logic sfp_1_rxn,
  output logic sfp_1_txp,
  output logic sfp_1_txn,

  // SFP 2 10GBASE-R serial lanes (GTYE4_CHANNEL_X0Y14: OUCH, telemetry, control)
  input  logic sfp_2_rxp,
  input  logic sfp_2_rxn,
  output logic sfp_2_txp,
  output logic sfp_2_txn,

  // User status LEDs (LVCMOS33)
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

  // XGMII idle: every lane carries the /I/ control character 0x07.
  localparam logic [63:0] XGMII_IDLE_D = {8{8'h07}};
  localparam logic [7:0]  XGMII_IDLE_C = 8'hFF;

  // Power-up reset length in clk cycles (our choice: 255, about 1.6 us).
  localparam int POR_W = 8;

  // Free-running counter width; bit LED_W-1 toggles about every 0.43 s at 156.25 MHz.
  localparam int LED_W = 27;

  // ===========================================================================
  // Clocks and the Ethernet IP
  // ===========================================================================
  logic clk;        // user clock = tx_mii_clk_0 from the IP
  logic clk_100;    // 100 MHz oscillator, IP dclk only

  IBUFDS u_ibufds_clk100 (
    .I  (diff_100mhz_clk_p),
    .IB (diff_100mhz_clk_n),
    .O  (clk_100)
  );

  logic        user_tx_reset_0;
  logic        stat_rx_block_lock_0, stat_rx_status_0;
  logic        stat_rx_block_lock_1, stat_rx_status_1;
  logic [63:0] rx_mii_d_0;
  logic [7:0]  rx_mii_c_0;

  logic        tx_mii_clk_1, user_tx_reset_1;
  logic [63:0] rx_mii_d_1;
  logic [7:0]  rx_mii_c_1;
  logic [63:0] sfp2_txd;
  logic [7:0]  sfp2_txc;

  // IP outputs main does not use: other clocks, RX resets and diagnostic PCS status,
  // kept as named nets so they can be marked for debug in Vivado.
  /* verilator lint_off UNUSEDSIGNAL */
  logic        gt_refclk_out;
  logic        rx_clk_out_0, rx_clk_out_1;
  logic        rxrecclkout_0, rxrecclkout_1;
  logic        user_rx_reset_0, user_rx_reset_1;
  logic        gtpowergood_out_0, gtpowergood_out_1;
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
  /* verilator lint_on UNUSEDSIGNAL */

  // Vivado 2026.1 port set. sys_reset comes straight from PERST# (it is an asynchronous
  // input of the IP, so no logic runs on clk_100), and both TX MII ports send idle.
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
    .sys_reset                    (!pcie_perstn_rst),

    // Channel 0 (SFP 1: inbound MoldUDP64 / ITCH 5.0)
    .rx_core_clk_0                (clk),
    .rx_reset_0                   (1'b0),
    .tx_reset_0                   (1'b0),
    .rx_clk_out_0                 (rx_clk_out_0),
    .tx_mii_clk_0                 (clk),
    .user_rx_reset_0              (user_rx_reset_0),
    .user_tx_reset_0              (user_tx_reset_0),
    .gt_loopback_in_0             (3'b000),
    .qpllreset_in_0               (1'b0),
    .tx_mii_d_0                   (XGMII_IDLE_D),
    .tx_mii_c_0                   (XGMII_IDLE_C),
    .rx_mii_d_0                   (rx_mii_d_0),
    .rx_mii_c_0                   (rx_mii_c_0),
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

    // Channel 1 (SFP 2: OUCH, telemetry and control to/from the host)
    .rx_core_clk_1                (clk),
    .rx_reset_1                   (1'b0),
    .tx_reset_1                   (1'b0),
    .rx_clk_out_1                 (rx_clk_out_1),
    .tx_mii_clk_1                 (tx_mii_clk_1),
    .user_rx_reset_1              (user_rx_reset_1),
    .user_tx_reset_1              (user_tx_reset_1),
    .gt_loopback_in_1             (3'b000),
    .tx_mii_d_1                   (sfp2_txd),
    .tx_mii_c_1                   (sfp2_txc),
    .rx_mii_d_1                   (rx_mii_d_1),
    .rx_mii_c_1                   (rx_mii_c_1),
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

  // ===========================================================================
  // Reset: VIO probe_out0, host RESET command, or a power-up counter
  // ===========================================================================
  logic             rst;
  logic             rst_link;          // power-up only: SFP 2 link logic
  logic             vio_rst;
  logic             vio_trade_enable;
  logic             ctrl_rst_req, ctrl_trade_enable;
  logic             trade_enable;
  logic [POR_W-1:0] por_cnt;
  logic             por_done;
  logic [3:0]       ctrl_rst_cnt;      // stretches a RESET command to 16 cycles

  assign por_done = &por_cnt;

  // Counts up once after configuration (flip-flops start at 0) and again whenever the
  // IP resets this clock domain; user_tx_reset_0 is synchronous to tx_mii_clk_0 = clk.
  always_ff @(posedge clk) begin
    if (user_tx_reset_0) begin
      por_cnt <= '0;
    end else if (!por_done) begin
      por_cnt <= por_cnt + 1'b1;
    end
  end

  // Stretches the host's one-cycle RESET request.
  always_ff @(posedge clk) begin
    if (!por_done) begin
      ctrl_rst_cnt <= '0;
    end else if (ctrl_rst_req) begin
      ctrl_rst_cnt <= 4'hF;
    end else if (ctrl_rst_cnt != 4'd0) begin
      ctrl_rst_cnt <= ctrl_rst_cnt - 4'd1;
    end
  end

  // Registers the resets so their large fan-out starts at a flip-flop.
  always_ff @(posedge clk) begin
    rst      <= vio_rst || !por_done || (ctrl_rst_cnt != 4'd0);
    rst_link <= !por_done;
  end

  // Trading is on when either the host (control frame) or the VIO switches it on.
  assign trade_enable = vio_trade_enable || ctrl_trade_enable;

  // ===========================================================================
  // Datapath: XGMII -> eth_rx_mac -> udp_mold_parser -> msg_fifo -> tracker_core
  // ===========================================================================
  logic [63:0] frm_tdata;
  logic [7:0]  frm_tkeep;
  logic        frm_tlast, frm_tvalid, frm_tready;

  logic [63:0] mold_tdata;
  logic [7:0]  mold_tkeep;
  logic        mold_tlast, mold_tvalid, mold_tready;

  logic [63:0] msg_tdata;
  logic [7:0]  msg_tkeep;
  logic        msg_tlast, msg_tvalid, msg_tready;

  logic        mac_fault_req, mold_fault_req;
  fault_code_e mac_fault_code, mold_fault_code;
  logic        ext_fault_req;
  fault_code_e ext_fault_code;

  eth_rx_mac u_mac (
    .clk        (clk),
    .rst        (rst),
    .xgmii_rxd  (rx_mii_d_0),
    .xgmii_rxc  (rx_mii_c_0),
    .m_tdata    (frm_tdata),
    .m_tkeep    (frm_tkeep),
    .m_tlast    (frm_tlast),
    .m_tvalid   (frm_tvalid),
    .m_tready   (frm_tready),
    .fault_req  (mac_fault_req),
    .fault_code (mac_fault_code)
  );

  udp_mold_parser #(
    .UDP_PORT (UDP_PORT),
    .SYMBOL   (SYMBOL)      // pre-filter: same stock as itch_parser
  ) u_mold (
    .clk        (clk),
    .rst        (rst),
    .s_tdata    (frm_tdata),
    .s_tkeep    (frm_tkeep),
    .s_tlast    (frm_tlast),
    .s_tvalid   (frm_tvalid),
    .s_tready   (frm_tready),
    .m_tdata    (mold_tdata),
    .m_tkeep    (mold_tkeep),
    .m_tlast    (mold_tlast),
    .m_tvalid   (mold_tvalid),
    .m_tready   (mold_tready),
    .fault_req  (mold_fault_req),
    .fault_code (mold_fault_code)
  );

  // Input FIFO: absorbs tracker stalls so packed MoldUDP64 packets do not overrun the
  // parser's byte queue; passes beats straight through (no latency) when empty.
  msg_fifo u_fifo (
    .clk      (clk),
    .rst      (rst),
    .s_tdata  (mold_tdata),
    .s_tkeep  (mold_tkeep),
    .s_tlast  (mold_tlast),
    .s_tvalid (mold_tvalid),
    .s_tready (mold_tready),
    .m_tdata  (msg_tdata),
    .m_tkeep  (msg_tkeep),
    .m_tlast  (msg_tlast),
    .m_tvalid (msg_tvalid),
    .m_tready (msg_tready)
  );

  // Our choice: if both front-end modules fault in the same cycle, the MAC's code wins
  // (a bad frame usually explains a sequence gap, not the other way round).
  assign ext_fault_req  = mac_fault_req || mold_fault_req;
  assign ext_fault_code = mac_fault_req ? mac_fault_code : mold_fault_code;

  logic               fault;
  fault_code_e        fault_code;
  logic               req_valid;
  logic               dbg_bid_valid, dbg_ask_valid;
  logic [31:0]        dbg_bid_price, dbg_ask_price;
  logic [31:0]        dbg_shares_before, dbg_shares_after;
  logic [2:0]         dbg_state;
  logic [31:0]        dbg_position;
  logic [31:0]        dbg_last;
  logic signed [32:0] dbg_deriv;

  order_req_t req;
  ouch_evt_t  evt;
  logic       evt_valid;
  log_rec_t   log_rec;
  logic       log_valid;

  tracker_core #(
    .SYMBOL         (SYMBOL),
    .OPEN_PRICE     (OPEN_PRICE),
    .INTERVAL_SHIFT (INTERVAL_SHIFT),
    .FILL_K         (FILL_K)
  ) u_core (
    .clk               (clk),
    .rst               (rst),
    .s_tdata           (msg_tdata),
    .s_tkeep           (msg_tkeep),
    .s_tlast           (msg_tlast),
    .s_tvalid          (msg_tvalid),
    .s_tready          (msg_tready),
    .ext_fault_req     (ext_fault_req),
    .ext_fault_code    (ext_fault_code),
    .trade_enable      (trade_enable),
    .req               (req),
    .req_valid         (req_valid),
    .evt               (evt),
    .evt_valid         (evt_valid),
    .log_rec           (log_rec),
    .log_valid         (log_valid),
    .fault             (fault),
    .fault_code        (fault_code),
    .dbg_bid_valid     (dbg_bid_valid),
    .dbg_bid_price     (dbg_bid_price),
    .dbg_ask_valid     (dbg_ask_valid),
    .dbg_ask_price     (dbg_ask_price),
    .dbg_shares_before (dbg_shares_before),
    .dbg_shares_after  (dbg_shares_after),
    .dbg_state         (dbg_state),
    .dbg_position      (dbg_position),
    .dbg_last          (dbg_last),
    .dbg_deriv         (dbg_deriv)
  );

  // ===========================================================================
  // SFP 2: OUCH replies and control in, OUCH orders and telemetry out
  // ===========================================================================
  logic [63:0] s2_tdata;
  logic [7:0]  s2_tkeep;
  logic        s2_tlast, s2_tvalid;
  logic        s2_mac_bad;
  logic        host_valid;
  logic [47:0] host_mac;
  logic [31:0] host_ip;
  logic        s2_wr_en, s2_prog_full;
  logic [76:0] s2_wr_data;
  logic [15:0] s2_rx_bad;

  // Counters exposed for debug (marked in Vivado if needed).
  /* verilator lint_off UNUSEDSIGNAL */
  fault_code_e s2_mac_code;
  logic [15:0] s2_rx_ouch, s2_rx_dropped, s2_ouch_sent, s2_ouch_drops, s2_telem_drops;
  logic [15:0] s2_tx_underruns;        // tx_mii_clk_1 domain
  /* verilator lint_on UNUSEDSIGNAL */

  eth_rx_mac u_mac2 (
    .clk        (clk),
    .rst        (rst_link),
    .xgmii_rxd  (rx_mii_d_1),
    .xgmii_rxc  (rx_mii_c_1),
    .m_tdata    (s2_tdata),
    .m_tkeep    (s2_tkeep),
    .m_tlast    (s2_tlast),
    .m_tvalid   (s2_tvalid),
    .m_tready   (1'b1),
    .fault_req  (s2_mac_bad),
    .fault_code (s2_mac_code)
  );

  sfp2_rx #(
    .FPGA_IP (FPGA_IP)
  ) u_sfp2_rx (
    .clk               (clk),
    .rst_link          (rst_link),
    .s_tdata           (s2_tdata),
    .s_tkeep           (s2_tkeep),
    .s_tlast           (s2_tlast),
    .s_tvalid          (s2_tvalid),
    .mac_bad           (s2_mac_bad),
    .evt               (evt),
    .evt_valid         (evt_valid),
    .host_valid        (host_valid),
    .host_mac          (host_mac),
    .host_ip           (host_ip),
    .ctrl_rst_req      (ctrl_rst_req),
    .ctrl_trade_enable (ctrl_trade_enable),
    .rx_ouch           (s2_rx_ouch),
    .rx_dropped        (s2_rx_dropped),
    .rx_bad            (s2_rx_bad)
  );

  sfp2_tx #(
    .FPGA_MAC (FPGA_MAC),
    .FPGA_IP  (FPGA_IP),
    .SYMBOL   (SYMBOL)
  ) u_sfp2_tx (
    .clk            (clk),
    .rst_link       (rst_link),
    .host_valid     (host_valid),
    .host_mac       (host_mac),
    .host_ip        (host_ip),
    .req            (req),
    .req_valid      (req_valid),
    .log_rec        (log_rec),
    .log_valid      (log_valid),
    .bid_valid      (dbg_bid_valid),
    .bid_price      (dbg_bid_price),
    .ask_valid      (dbg_ask_valid),
    .ask_price      (dbg_ask_price),
    .dec_state      (dbg_state),
    .position       (dbg_position),
    .last_volume    (dbg_last),
    .fault          (fault),
    .fault_code     (fault_code),
    .trade_enable   (trade_enable),
    .rx_bad         (s2_rx_bad),
    .fifo_wr_en     (s2_wr_en),
    .fifo_wr_data   (s2_wr_data),
    .fifo_prog_full (s2_prog_full),
    .ouch_sent      (s2_ouch_sent),
    .ouch_drops     (s2_ouch_drops),
    .telem_drops    (s2_telem_drops)
  );

  sfp2_tx_cdc u_sfp2_tx_cdc (
    .wr_clk    (clk),
    .wr_rst    (rst_link),
    .wr_en     (s2_wr_en),
    .wr_data   (s2_wr_data),
    .prog_full (s2_prog_full),
    .rd_clk    (tx_mii_clk_1),
    .rd_rst    (user_tx_reset_1),
    .xgmii_txd (sfp2_txd),
    .xgmii_txc (sfp2_txc),
    .underruns (s2_tx_underruns)
  );

  // ===========================================================================
  // Debug cores (fpga/create_debug_ip.tcl)
  // ===========================================================================
  vio_0 u_vio (
    .clk        (clk),
    .probe_in0  (fault),
    .probe_in1  (fault_code),
    .probe_out0 (vio_rst),
    .probe_out1 (vio_trade_enable)    // init 0: trading off
  );

  // Five packed probes: Vivado's free (BASIC) license allows at most 5 ILA probes
  // ([Chipscope 16-620] at synthesis); total width is not limited. Bit order within
  // each probe is MSB first as listed (e.g. probe0[65] = bid valid).
  ila_0 u_ila (
    .clk     (clk),
    .probe0  ({dbg_bid_valid, dbg_bid_price, dbg_ask_valid, dbg_ask_price}),  // 66
    .probe1  ({dbg_shares_before, dbg_shares_after}),                         // 64
    .probe2  ({dbg_state, dbg_position}),                                     // 35
    .probe3  ({dbg_last, dbg_deriv}),                                         // 65
    .probe4  ({req_valid, fault})                                             // 2
  );

  // ===========================================================================
  // SFP sideband synchronizer and LEDs
  // ===========================================================================
  // The I2C lines are not used; they stay ports so the XDC's pull-ups apply.
  /* verilator lint_off UNUSEDSIGNAL */
  logic iic_unused;
  assign iic_unused = IIC_SDA_SFP_1 ^ IIC_SCL_SFP_1 ^ IIC_SDA_SFP_2 ^ IIC_SCL_SFP_2;
  /* verilator lint_on UNUSEDSIGNAL */

  // SFP pins are asynchronous; the PCS lock bits are only LED inputs, so they share
  // the same two-flop synchronizer rather than reasoning about their clock.
  (* ASYNC_REG = "TRUE" *) logic [7:0] sideband_meta, sideband_sync;

  // Two-flop synchronizer for the SFP status pins and PCS lock (no reset needed).
  always_ff @(posedge clk) begin
    sideband_meta <= {SFP_1_MOD_DEF_0, SFP_1_TX_FAULT, SFP_1_LOS,
                      stat_rx_block_lock_0 && stat_rx_status_0,
                      SFP_2_MOD_DEF_0, SFP_2_TX_FAULT, SFP_2_LOS,
                      stat_rx_block_lock_1 && stat_rx_status_1};
    sideband_sync <= sideband_meta;
  end

  // An SFP is ok when a module is present (MOD_DEF_0 low), with light, no TX
  // fault, and the PCS has block lock.
  logic sfp1_ok, sfp2_ok;
  assign sfp1_ok = !sideband_sync[7] && !sideband_sync[6] && !sideband_sync[5] && sideband_sync[4];
  assign sfp2_ok = !sideband_sync[3] && !sideband_sync[2] && !sideband_sync[1] && sideband_sync[0];

  logic [LED_W-1:0] led_cnt;     // free-running counter for heartbeat and fault blink
  logic             frame_seen;  // sticky: a frame came out of the MAC since reset

  // Runs the LED counter and remembers whether any frame has arrived.
  always_ff @(posedge clk) begin
    if (rst) begin
      led_cnt    <= '0;
      frame_seen <= 1'b0;
    end else begin
      led_cnt <= led_cnt + 1'b1;
      if (frm_tvalid) frame_seen <= 1'b1;
    end
  end

  // Drives the LEDs (our status choice, used when there is no fault):
  //   R = SFP 1 link down (no ITCH link)    G = trade_enable (host or VIO)
  //   H = heartbeat (clk running)           1 = a frame has arrived since reset
  //   2 = decision state != IDLE            3 = holding a position
  //   4 = book has both best bid and ask
  // On a fault (handoff Fault handling step 4) all seven user LEDs blink together.
  always_ff @(posedge clk) begin
    if (rst) begin
      {GPIO_LED_R, GPIO_LED_G, GPIO_LED_H, GPIO_LED_1,
       GPIO_LED_2, GPIO_LED_3, GPIO_LED_4} <= '0;
      SFP_1_LED <= 1'b0;
      SFP_2_LED <= 1'b0;
    end else begin
      if (fault) begin
        {GPIO_LED_R, GPIO_LED_G, GPIO_LED_H, GPIO_LED_1,
         GPIO_LED_2, GPIO_LED_3, GPIO_LED_4} <= {7{led_cnt[LED_W-1]}};
      end else begin
        GPIO_LED_R <= !sfp1_ok;
        GPIO_LED_G <= trade_enable;
        GPIO_LED_H <= led_cnt[LED_W-1];
        GPIO_LED_1 <= frame_seen;
        GPIO_LED_2 <= (dbg_state != 3'd0);
        GPIO_LED_3 <= (dbg_position != 32'd0);
        GPIO_LED_4 <= dbg_bid_valid && dbg_ask_valid;
      end
      SFP_1_LED <= sfp1_ok;
      SFP_2_LED <= sfp2_ok;
    end
  end

endmodule
