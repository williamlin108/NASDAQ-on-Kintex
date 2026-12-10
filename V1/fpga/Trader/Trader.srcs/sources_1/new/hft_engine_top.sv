`timescale 1ns / 1ps
/*
 * Pure AXI-Stream top-level HFT engine core for NASDAQ ITCH 5.0 -> 0+ Strategy -> OUCH 4.2.
 *
 * Connects:
 *   1. moldudp_itch_parser     (SFP 1 RX: Ethernet/IPv4/UDP/MoldUDP64/ITCH 5.0 cut-through)
 *   2. spread_tracker          (4-way UltraRAM order hashmap + O(1) BBO + queue position)
 *   3. volumeDerivativeTracker (16-micro-bucket timestamp-driven signed order-flow tracker)
 *   4. decision_matrix         (Symmetric 0+ spread-capture FSM with atomic Replace-IOC scratch)
 *   5. ouch_io                 (SFP 2 RX/TX: ARP + IPv4/TCP + SoupBinTCP + OUCH 4.2)
 */

module hft_engine_top
  import hft_pkg::*;
#(
  parameter int unsigned        HASH_IDX_W            = 12, // 12 (16K orders) for fast sim; 14 (64K URAM) on XCKU3P
  parameter int unsigned        BUCKET_SHIFT          = 16,
  parameter logic [31:0]        DEFAULT_LOT_SHARES    = 32'd100,
  parameter logic [31:0]        CFG_MAX_AHEAD         = 32'd200,
  parameter logic [31:0]        CFG_TOO_DEEP          = 32'd500,
  parameter logic [31:0]        CFG_MIN_BACKING       = 32'd300,
  parameter logic [31:0]        CFG_SCRATCH_MIN       = 32'd200,
  parameter logic signed [31:0] CFG_ENTRY_FLOW        = 32'sd100,
  parameter logic signed [31:0] CFG_TOXIC_FLOW        = 32'sd300,
  parameter int unsigned        CFG_BUILD_TIMEOUT_CYC = 15625,
  parameter int unsigned        CFG_COOLDOWN_CYC      = 1562
) (
  input  logic               clk,
  input  logic               rst_n,

  // Strategy & Market-Data Configuration
  input  logic               trading_enable_i,
  input  logic               cfg_replay_mode_i,
  input  logic [15:0]        cfg_stock_locate_i,
  input  logic [63:0]        cfg_target_ticker_i,
  input  logic [31:0]        cfg_base_price_i,
  input  logic [15:0]        cfg_itch_udp_port_i,

  // OUCH / Point-to-Point TCP Network Configuration
  input  logic [47:0]        cfg_local_mac_i,
  input  logic [47:0]        cfg_remote_mac_i,
  input  logic [31:0]        cfg_local_ip_i,
  input  logic [31:0]        cfg_remote_ip_i,
  input  logic [15:0]        cfg_local_port_i,
  input  logic [15:0]        cfg_remote_port_i,

  // SFP 1 Inbound 10GbE AXI-Stream (MoldUDP64 / ITCH 5.0)
  input  logic [63:0]        s_axis_itch_tdata,
  input  logic [7:0]         s_axis_itch_tkeep,
  input  logic               s_axis_itch_tvalid,
  input  logic               s_axis_itch_tlast,
  output logic               s_axis_itch_tready,

  // SFP 2 Inbound 10GbE AXI-Stream (ARP / IPv4 / TCP / SoupBinTCP / OUCH 4.2)
  input  logic [63:0]        s_axis_ouch_rx_tdata,
  input  logic [7:0]         s_axis_ouch_rx_tkeep,
  input  logic               s_axis_ouch_rx_tvalid,
  input  logic               s_axis_ouch_rx_tlast,
  output logic               s_axis_ouch_rx_tready,

  // SFP 2 Outbound 10GbE AXI-Stream (ARP / IPv4 / TCP / SoupBinTCP / OUCH 4.2)
  output logic [63:0]        m_axis_ouch_tx_tdata,
  output logic [7:0]         m_axis_ouch_tx_tkeep,
  output logic               m_axis_ouch_tx_tvalid,
  output logic               m_axis_ouch_tx_tlast,
  input  logic               m_axis_ouch_tx_tready,

  // Status & Telemetry Outputs
  output trader_state_e      state_o,
  output logic signed [31:0] position_shares_o,
  output logic [31:0]        trades_won_o,
  output logic [31:0]        trades_scratched_o,
  output logic [31:0]        trades_stopped_o,
  output logic [15:0]        active_locate_o,
  output logic               trading_halted_o,
  output logic               seq_gap_detected_o,
  output logic               tcp_established_o,
  output logic [31:0]        rx_msg_count_o
);

  localparam logic [63:0] DEFAULT_STOCK_ASCII = 64'h4141_504C_2020_2020; // "AAPL    "

  itch_event_t           itch_evt;
  exec_flow_t            exec_flow;
  bbo_queue_t            bbo_queue;
  vol_signal_t           vol_sig;
  ouch_tx_cmd_t          ouch_tx_cmd;
  logic                  ouch_tx_ready;
  ouch_rx_evt_t          ouch_rx_evt;

  logic [PRICE_BITS-1:0] query_price_idx;
  logic                  order_sent_valid;
  side_e                 order_sent_side;
  logic [PRICE_BITS-1:0] order_sent_price_idx;
  logic [31:0]           order_sent_shares;
  logic                  order_clear;
  logic                  trading_halted;
  logic [63:0]           ouch_stock_symbol;
  logic                  rst_async_n;

  // Synchronous reset fanout register feeding async-CLR submodules so rst_n
  // remains purely synchronous at the hft_engine_top boundary (zero SYNCASYNCNET).
  always_ff @(posedge clk) begin
    rst_async_n <= rst_n;
  end

  assign trading_halted_o  = trading_halted;
  assign ouch_stock_symbol = (cfg_target_ticker_i != 64'd0)
                             ? cfg_target_ticker_i
                             : DEFAULT_STOCK_ASCII;

  moldudp_itch_parser u_itch_parser (
    .clk                 (clk),
    .rst_n               (rst_n),
    .cfg_stock_locate_i  (cfg_stock_locate_i),
    .cfg_target_ticker_i (cfg_target_ticker_i),
    .cfg_base_price_i    (cfg_base_price_i),
    .cfg_itch_udp_port_i (cfg_itch_udp_port_i),
    .s_axis_tdata        (s_axis_itch_tdata),
    .s_axis_tkeep        (s_axis_itch_tkeep),
    .s_axis_tvalid       (s_axis_itch_tvalid),
    .s_axis_tlast        (s_axis_itch_tlast),
    .s_axis_tready       (s_axis_itch_tready),
    .itch_evt_o          (itch_evt),
    .active_locate_o     (active_locate_o),
    .trading_halted_o    (trading_halted),
    .seq_gap_detected_o  (seq_gap_detected_o),
    .rx_msg_count_o      (rx_msg_count_o)
  );

  spread_tracker #(
    .HASH_IDX_W (HASH_IDX_W)
  ) u_spread_tracker (
    .clk                    (clk),
    .rst_n                  (rst_n),
    .cfg_replay_mode_i      (cfg_replay_mode_i),
    .itch_evt_i             (itch_evt),
    .order_sent_valid_i     (order_sent_valid),
    .order_sent_side_i      (order_sent_side),
    .order_sent_price_idx_i (order_sent_price_idx),
    .order_sent_shares_i    (order_sent_shares),
    .ouch_rx_i              (ouch_rx_evt),
    .order_clear_i          (order_clear),
    .query_price_idx_i      (query_price_idx),
    .bbo_o                  (bbo_queue),
    .exec_flow_o            (exec_flow)
  );

  volumeDerivativeTracker #(
    .BUCKET_SHIFT (BUCKET_SHIFT)
  ) u_vol_tracker (
    .clk         (clk),
    .rst_n       (rst_async_n),
    .itch_evt_i  (itch_evt),
    .exec_flow_i (exec_flow),
    .bbo_i       (bbo_queue),
    .vol_sig_o   (vol_sig)
  );

  decision_matrix #(
    .DEFAULT_LOT_SHARES    (DEFAULT_LOT_SHARES),
    .CFG_MAX_AHEAD         (CFG_MAX_AHEAD),
    .CFG_TOO_DEEP          (CFG_TOO_DEEP),
    .CFG_MIN_BACKING       (CFG_MIN_BACKING),
    .CFG_SCRATCH_MIN       (CFG_SCRATCH_MIN),
    .CFG_ENTRY_FLOW        (CFG_ENTRY_FLOW),
    .CFG_TOXIC_FLOW        (CFG_TOXIC_FLOW),
    .CFG_BUILD_TIMEOUT_CYC (CFG_BUILD_TIMEOUT_CYC),
    .CFG_COOLDOWN_CYC      (CFG_COOLDOWN_CYC)
  ) u_decision_matrix (
    .clk                    (clk),
    .rst_n                  (rst_async_n),
    .trading_enable_i       (trading_enable_i),
    .trading_halted_i       (trading_halted),
    .cfg_base_price_i       (cfg_base_price_i),
    .bbo_i                  (bbo_queue),
    .vol_sig_i              (vol_sig),
    .query_price_idx_o      (query_price_idx),
    .order_sent_valid_o     (order_sent_valid),
    .order_sent_side_o      (order_sent_side),
    .order_sent_price_idx_o (order_sent_price_idx),
    .order_sent_shares_o    (order_sent_shares),
    .order_clear_o          (order_clear),
    .ouch_tx_o              (ouch_tx_cmd),
    .ouch_tx_ready_i        (ouch_tx_ready),
    .ouch_rx_i              (ouch_rx_evt),
    .state_o                (state_o),
    .position_shares_o      (position_shares_o),
    .trades_won_o           (trades_won_o),
    .trades_scratched_o     (trades_scratched_o),
    .trades_stopped_o       (trades_stopped_o)
  );

  ouch_io u_ouch_io (
    .clk                (clk),
    .rst_n              (rst_n),
    .cfg_local_mac_i    (cfg_local_mac_i),
    .cfg_remote_mac_i   (cfg_remote_mac_i),
    .cfg_local_ip_i     (cfg_local_ip_i),
    .cfg_remote_ip_i    (cfg_remote_ip_i),
    .cfg_local_port_i   (cfg_local_port_i),
    .cfg_remote_port_i  (cfg_remote_port_i),
    .cfg_stock_symbol_i (ouch_stock_symbol),
    .ouch_tx_i          (ouch_tx_cmd),
    .ouch_tx_ready_o    (ouch_tx_ready),
    .ouch_rx_o          (ouch_rx_evt),
    .tcp_established_o  (tcp_established_o),
    .s_axis_rx_tdata    (s_axis_ouch_rx_tdata),
    .s_axis_rx_tkeep    (s_axis_ouch_rx_tkeep),
    .s_axis_rx_tvalid   (s_axis_ouch_rx_tvalid),
    .s_axis_rx_tlast    (s_axis_ouch_rx_tlast),
    .s_axis_rx_tready   (s_axis_ouch_rx_tready),
    .m_axis_tx_tdata    (m_axis_ouch_tx_tdata),
    .m_axis_tx_tkeep    (m_axis_ouch_tx_tkeep),
    .m_axis_tx_tvalid   (m_axis_ouch_tx_tvalid),
    .m_axis_tx_tlast    (m_axis_ouch_tx_tlast),
    .m_axis_tx_tready   (m_axis_ouch_tx_tready)
  );

endmodule
