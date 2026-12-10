`timescale 1ns / 1ps
/*
 * End-to-end closed-loop SystemVerilog testbench for hft_engine_top.
 * Drives raw 64-bit AXI-Stream Ethernet/IPv4/UDP/MoldUDP64/ITCH 5.0 frames into
 * SFP1 RX and emulates a SoupBinTCP/OUCH 4.2 exchange on SFP2 RX/TX to verify:
 *   1. +1 tick profitable 0+ queue-snipe trade
 *   2. 0-tick atomic OUCH Replace-IOC scratch when entry cushion collapses
 *   3. Stock trading halt ('H') kill-switch response
 */

module tb_hft_system;
  import hft_pkg::*;

  localparam logic [47:0] FPGA_MAC   = 48'h02_00_00_00_00_01;
  localparam logic [47:0] HOST_MAC   = 48'h1C_34_DA_72_C4_9F;
  localparam logic [31:0] FPGA_IP    = 32'h0A_00_00_02; // 10.0.0.2
  localparam logic [31:0] HOST_IP    = 32'h0A_00_00_01; // 10.0.0.1
  localparam logic [15:0] FPGA_PORT  = 16'd9000;
  localparam logic [15:0] HOST_PORT  = 16'd9001;
  localparam logic [15:0] ITCH_PORT  = 16'd12345;
  localparam logic [15:0] LOCATE_ID  = 16'd42;
  localparam logic [63:0] TICKER_SYM = "NVDA    ";
  localparam logic [31:0] BASE_PRICE = 32'd1_800_000;   // $180.0000
  localparam logic [79:0] SESSION_ID = "SESSION001";

  logic clk;
  logic rst_n;

  logic [63:0] s_axis_itch_tdata;
  logic [7:0]  s_axis_itch_tkeep;
  logic        s_axis_itch_tvalid;
  logic        s_axis_itch_tlast;
  logic        s_axis_itch_tready;

  logic [63:0] s_axis_ouch_rx_tdata;
  logic [7:0]  s_axis_ouch_rx_tkeep;
  logic        s_axis_ouch_rx_tvalid;
  logic        s_axis_ouch_rx_tlast;
  logic        s_axis_ouch_rx_tready;

  logic [63:0] m_axis_ouch_tx_tdata;
  logic [7:0]  m_axis_ouch_tx_tkeep;
  logic        m_axis_ouch_tx_tvalid;
  logic        m_axis_ouch_tx_tlast;
  logic        m_axis_ouch_tx_tready;

  trader_state_e      state_o;
  logic signed [31:0] position_shares_o;
  logic [31:0]        trades_won_o;
  logic [31:0]        trades_scratched_o;
  logic [31:0]        trades_stopped_o;
  logic [15:0]        active_locate_o;
  logic               trading_halted_o;
  logic               seq_gap_detected_o;
  logic               tcp_established_o;
  logic [31:0]        rx_msg_count_o;

  logic [63:0] mold_seq;
  logic [31:0] host_tcp_seq;
  logic [31:0] host_tcp_ack;

  byte unsigned tx_cap_buf [0:511];
  int           tx_cap_len;
  logic         tx_frame_seen;
  logic [7:0]   last_ouch_type;
  logic [7:0]   last_ouch_token [0:13];
  logic [7:0]   last_ouch_repl_token [0:13];
  logic [31:0]  last_ouch_shares;
  logic [31:0]  last_ouch_price;
  logic [31:0]  last_ouch_tif;

  always #3.2 clk = ~clk; // 156.25 MHz

  hft_engine_top #(
    .HASH_IDX_W  (10),
    .BUCKET_SHIFT(10)
  ) u_dut (
    .clk                   (clk),
    .rst_n                 (rst_n),
    .trading_enable_i      (1'b1),
    .cfg_replay_mode_i     (1'b1),
    .cfg_stock_locate_i    (LOCATE_ID),
    .cfg_target_ticker_i   (TICKER_SYM),
    .cfg_base_price_i      (BASE_PRICE),
    .cfg_itch_udp_port_i   (ITCH_PORT),
    .cfg_local_mac_i       (FPGA_MAC),
    .cfg_remote_mac_i      (HOST_MAC),
    .cfg_local_ip_i        (FPGA_IP),
    .cfg_remote_ip_i       (HOST_IP),
    .cfg_local_port_i      (FPGA_PORT),
    .cfg_remote_port_i     (HOST_PORT),
    .s_axis_itch_tdata     (s_axis_itch_tdata),
    .s_axis_itch_tkeep     (s_axis_itch_tkeep),
    .s_axis_itch_tvalid    (s_axis_itch_tvalid),
    .s_axis_itch_tlast     (s_axis_itch_tlast),
    .s_axis_itch_tready    (s_axis_itch_tready),
    .s_axis_ouch_rx_tdata  (s_axis_ouch_rx_tdata),
    .s_axis_ouch_rx_tkeep  (s_axis_ouch_rx_tkeep),
    .s_axis_ouch_rx_tvalid (s_axis_ouch_rx_tvalid),
    .s_axis_ouch_rx_tlast  (s_axis_ouch_rx_tlast),
    .s_axis_ouch_rx_tready (s_axis_ouch_rx_tready),
    .m_axis_ouch_tx_tdata  (m_axis_ouch_tx_tdata),
    .m_axis_ouch_tx_tkeep  (m_axis_ouch_tx_tkeep),
    .m_axis_ouch_tx_tvalid (m_axis_ouch_tx_tvalid),
    .m_axis_ouch_tx_tlast  (m_axis_ouch_tx_tlast),
    .m_axis_ouch_tx_tready (m_axis_ouch_tx_tready),
    .state_o               (state_o),
    .position_shares_o     (position_shares_o),
    .trades_won_o          (trades_won_o),
    .trades_scratched_o    (trades_scratched_o),
    .trades_stopped_o      (trades_stopped_o),
    .active_locate_o       (active_locate_o),
    .trading_halted_o      (trading_halted_o),
    .seq_gap_detected_o    (seq_gap_detected_o),
    .tcp_established_o     (tcp_established_o),
    .rx_msg_count_o        (rx_msg_count_o)
  );

  /* Capture outbound Ethernet/IPv4/TCP/SoupBinTCP/OUCH frames from FPGA SFP2 TX. */
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      tx_cap_len    <= 0;
      tx_frame_seen <= 1'b0;
      last_ouch_type <= 8'h00;
    end else begin
      tx_frame_seen <= 1'b0;
      if (m_axis_ouch_tx_tvalid && m_axis_ouch_tx_tready) begin
        int nbytes;
        nbytes = 0;
        for (int b = 0; b < 8; b++) begin
          if (m_axis_ouch_tx_tkeep[b] && (tx_cap_len + b < 512)) begin
            tx_cap_buf[tx_cap_len + b] <= m_axis_ouch_tx_tdata[8*b +: 8];
            nbytes++;
          end
        end
        if (m_axis_ouch_tx_tlast) begin
          int total_len;
          total_len = tx_cap_len + nbytes;
          tx_cap_len <= 0;
          // Check IPv4 (0x0800) + TCP (0x06) + SoupBinTCP 'U' (offset 54+2 = 56)
          if (total_len >= 60 && m_axis_ouch_tx_tvalid) begin
            // Defer decode to NBA-safe task/inspection in next cycle via helper trigger
            tx_frame_seen <= 1'b1;
          end
        end else begin
          tx_cap_len <= tx_cap_len + nbytes;
        end
      end
    end
  end

  /* Stream an arbitrary byte buffer over the 64-bit ITCH AXI-Stream RX interface. */
  task automatic send_itch_eth_frame(input byte unsigned pkt[], input int pkt_len);
    int idx = 0;
    while (idx < pkt_len) begin
      s_axis_itch_tdata  <= '0;
      s_axis_itch_tkeep  <= '0;
      s_axis_itch_tvalid <= 1'b1;
      for (int b = 0; b < 8; b++) begin
        if (idx + b < pkt_len) begin
          s_axis_itch_tdata[8*b +: 8] <= pkt[idx + b];
          s_axis_itch_tkeep[b]        <= 1'b1;
        end
      end
      s_axis_itch_tlast <= ((idx + 8) >= pkt_len);
      do begin
        @(posedge clk);
      end while (!s_axis_itch_tready);
      idx += 8;
    end
    s_axis_itch_tvalid <= 1'b0;
    s_axis_itch_tlast  <= 1'b0;
    s_axis_itch_tkeep  <= '0;
    @(posedge clk);
  endtask

  /* Wrap a single ITCH message in Ethernet + IPv4 + UDP + MoldUDP64 and send it. */
  task automatic send_moldudp_single(input byte unsigned msg[], input int msg_len);
    byte unsigned frame[];
    int udp_len;
    int ip_len;
    int total_len;
    udp_len   = 8 + 20 + 2 + msg_len;
    ip_len    = 20 + udp_len;
    total_len = 14 + ip_len;
    frame     = new[total_len];

    // Ethernet II
    for (int i = 0; i < 6; i++) frame[i]     = FPGA_MAC[8*(5-i) +: 8];
    for (int i = 0; i < 6; i++) frame[6 + i] = HOST_MAC[8*(5-i) +: 8];
    frame[12] = 8'h08; frame[13] = 8'h00;

    // IPv4
    frame[14] = 8'h45; frame[15] = 8'h00;
    frame[16] = ip_len[15:8]; frame[17] = ip_len[7:0];
    frame[18] = 8'h00; frame[19] = 8'h01;
    frame[20] = 8'h40; frame[21] = 8'h00;
    frame[22] = 8'h40; frame[23] = 8'h11; // UDP
    frame[24] = 8'h00; frame[25] = 8'h00;
    for (int i = 0; i < 4; i++) frame[26 + i] = HOST_IP[8*(3-i) +: 8];
    for (int i = 0; i < 4; i++) frame[30 + i] = FPGA_IP[8*(3-i) +: 8];

    // UDP
    frame[34] = 8'h30; frame[35] = 8'h39;
    frame[36] = ITCH_PORT[15:8]; frame[37] = ITCH_PORT[7:0];
    frame[38] = udp_len[15:8];   frame[39] = udp_len[7:0];
    frame[40] = 8'h00;           frame[41] = 8'h00;

    // MoldUDP64 (20B) + 2B length + ITCH msg
    for (int i = 0; i < 10; i++) frame[42 + i] = SESSION_ID[8*(9-i) +: 8];
    for (int i = 0; i < 8; i++)  frame[52 + i] = mold_seq[8*(7-i) +: 8];
    frame[60] = 8'h00; frame[61] = 8'h01; // msg count = 1
    frame[62] = msg_len[15:8]; frame[63] = msg_len[7:0];
    for (int i = 0; i < msg_len; i++) frame[64 + i] = msg[i];

    mold_seq++;
    send_itch_eth_frame(frame, total_len);
  endtask

  /* Build and send an ITCH 'A' (Add Order, 36B) message. */
  task automatic send_itch_add(
    input logic [47:0] ts,
    input logic [63:0] order_ref,
    input byte         side_ch,
    input logic [31:0] shares,
    input logic [31:0] price
  );
    byte unsigned m[36];
    m[0] = "A";
    m[1] = LOCATE_ID[15:8]; m[2] = LOCATE_ID[7:0];
    m[3] = 8'h00;           m[4] = 8'h01;
    for (int i = 0; i < 6; i++) m[5 + i]  = ts[8*(5-i) +: 8];
    for (int i = 0; i < 8; i++) m[11 + i] = order_ref[8*(7-i) +: 8];
    m[19] = side_ch;
    for (int i = 0; i < 4; i++) m[20 + i] = shares[8*(3-i) +: 8];
    for (int i = 0; i < 8; i++) m[24 + i] = TICKER_SYM[8*(7-i) +: 8];
    for (int i = 0; i < 4; i++) m[32 + i] = price[8*(3-i) +: 8];
    send_moldudp_single(m, 36);
  endtask

  /* Build and send an ITCH 'E' (Order Executed, 31B) message. */
  task automatic send_itch_exec(
    input logic [47:0] ts,
    input logic [63:0] order_ref,
    input logic [31:0] exec_shares
  );
    byte unsigned m[31];
    m[0] = "E";
    m[1] = LOCATE_ID[15:8]; m[2] = LOCATE_ID[7:0];
    m[3] = 8'h00;           m[4] = 8'h01;
    for (int i = 0; i < 6; i++) m[5 + i]  = ts[8*(5-i) +: 8];
    for (int i = 0; i < 8; i++) m[11 + i] = order_ref[8*(7-i) +: 8];
    for (int i = 0; i < 4; i++) m[19 + i] = exec_shares[8*(3-i) +: 8];
    for (int i = 0; i < 8; i++) m[23 + i] = 8'h00;
    send_moldudp_single(m, 31);
  endtask

  /* Build and send an ITCH 'D' (Order Delete, 19B) message. */
  task automatic send_itch_delete(
    input logic [47:0] ts,
    input logic [63:0] order_ref
  );
    byte unsigned m[19];
    m[0] = "D";
    m[1] = LOCATE_ID[15:8]; m[2] = LOCATE_ID[7:0];
    m[3] = 8'h00;           m[4] = 8'h01;
    for (int i = 0; i < 6; i++) m[5 + i]  = ts[8*(5-i) +: 8];
    for (int i = 0; i < 8; i++) m[11 + i] = order_ref[8*(7-i) +: 8];
    send_moldudp_single(m, 19);
  endtask

  /* Build and send an ITCH 'H' (Stock Trading Action, 25B) message. */
  task automatic send_itch_trading_action(
    input logic [47:0] ts,
    input byte         state_ch
  );
    byte unsigned m[25];
    for (int i = 0; i < 25; i++) m[i] = 8'h20;
    m[0] = "H";
    m[1] = LOCATE_ID[15:8]; m[2] = LOCATE_ID[7:0];
    m[3] = 8'h00;           m[4] = 8'h01;
    for (int i = 0; i < 6; i++) m[5 + i]  = ts[8*(5-i) +: 8];
    for (int i = 0; i < 8; i++) m[11 + i] = TICKER_SYM[8*(7-i) +: 8];
    m[19] = state_ch;
    send_moldudp_single(m, 25);
  endtask

  /* Stream an arbitrary Ethernet/IPv4/TCP frame into SFP2 OUCH RX. */
  task automatic send_ouch_rx_frame(input byte unsigned pkt[], input int pkt_len);
    int idx = 0;
    while (idx < pkt_len) begin
      s_axis_ouch_rx_tdata  <= '0;
      s_axis_ouch_rx_tkeep  <= '0;
      s_axis_ouch_rx_tvalid <= 1'b1;
      for (int b = 0; b < 8; b++) begin
        if (idx + b < pkt_len) begin
          s_axis_ouch_rx_tdata[8*b +: 8] <= pkt[idx + b];
          s_axis_ouch_rx_tkeep[b]        <= 1'b1;
        end
      end
      s_axis_ouch_rx_tlast <= ((idx + 8) >= pkt_len);
      do begin
        @(posedge clk);
      end while (!s_axis_ouch_rx_tready);
      idx += 8;
    end
    s_axis_ouch_rx_tvalid <= 1'b0;
    s_axis_ouch_rx_tlast  <= 1'b0;
    s_axis_ouch_rx_tkeep  <= '0;
    @(posedge clk);
  endtask

  /* Compute RFC 1071 16-bit 1's-complement checksum over a byte slice. */
  function automatic logic [15:0] rfc1071_csum(input byte unsigned buf_in[], input int len);
    logic [31:0] acc = 32'd0;
    for (int i = 0; i < len; i += 2) begin
      logic [15:0] w;
      w = (i + 1 < len) ? {buf_in[i], buf_in[i+1]} : {buf_in[i], 8'h00};
      acc += {16'd0, w};
    end
    while ((acc >> 16) != 0)
      acc = (acc & 32'hFFFF) + (acc >> 16);
    return ~acc[15:0];
  endfunction

  /* Send a TCP segment (SYN or SoupBinTCP payload) from Host -> FPGA on SFP2 RX. */
  task automatic send_tcp_segment(
    input logic [7:0]   tcp_flags,
    input byte unsigned payload[],
    input int           payload_len
  );
    byte unsigned frame[];
    byte unsigned ip_hdr[20];
    byte unsigned pseudo[];
    int           tcp_len;
    int           ip_len;
    int           total_len;
    logic [15:0]  ip_csum;
    logic [15:0]  tcp_csum;

    tcp_len   = 20 + payload_len;
    ip_len    = 20 + tcp_len;
    total_len = 14 + ip_len;
    frame     = new[total_len];

    for (int i = 0; i < 6; i++) frame[i]     = FPGA_MAC[8*(5-i) +: 8];
    for (int i = 0; i < 6; i++) frame[6 + i] = HOST_MAC[8*(5-i) +: 8];
    frame[12] = 8'h08; frame[13] = 8'h00;

    ip_hdr[0] = 8'h45; ip_hdr[1] = 8'h00;
    ip_hdr[2] = ip_len[15:8]; ip_hdr[3] = ip_len[7:0];
    ip_hdr[4] = 8'h00; ip_hdr[5] = 8'h01;
    ip_hdr[6] = 8'h40; ip_hdr[7] = 8'h00;
    ip_hdr[8] = 8'h40; ip_hdr[9] = 8'h06;
    ip_hdr[10] = 8'h00; ip_hdr[11] = 8'h00;
    for (int i = 0; i < 4; i++) ip_hdr[12 + i] = HOST_IP[8*(3-i) +: 8];
    for (int i = 0; i < 4; i++) ip_hdr[16 + i] = FPGA_IP[8*(3-i) +: 8];
    ip_csum    = rfc1071_csum(ip_hdr, 20);
    ip_hdr[10] = ip_csum[15:8]; ip_hdr[11] = ip_csum[7:0];
    for (int i = 0; i < 20; i++) frame[14 + i] = ip_hdr[i];

    // TCP header
    frame[34] = HOST_PORT[15:8]; frame[35] = HOST_PORT[7:0];
    frame[36] = FPGA_PORT[15:8]; frame[37] = FPGA_PORT[7:0];
    for (int i = 0; i < 4; i++) frame[38 + i] = host_tcp_seq[8*(3-i) +: 8];
    for (int i = 0; i < 4; i++) frame[42 + i] = host_tcp_ack[8*(3-i) +: 8];
    frame[46] = 8'h50;
    frame[47] = tcp_flags;
    frame[48] = 8'hFF; frame[49] = 8'hFF;
    frame[50] = 8'h00; frame[51] = 8'h00;
    frame[52] = 8'h00; frame[53] = 8'h00;
    for (int i = 0; i < payload_len; i++) frame[54 + i] = payload[i];

    pseudo = new[12 + tcp_len];
    for (int i = 0; i < 4; i++) pseudo[i]     = HOST_IP[8*(3-i) +: 8];
    for (int i = 0; i < 4; i++) pseudo[4 + i] = FPGA_IP[8*(3-i) +: 8];
    pseudo[8] = 8'h00; pseudo[9] = 8'h06;
    pseudo[10] = tcp_len[15:8]; pseudo[11] = tcp_len[7:0];
    for (int i = 0; i < tcp_len; i++) pseudo[12 + i] = frame[34 + i];
    tcp_csum  = rfc1071_csum(pseudo, 12 + tcp_len);
    frame[50] = tcp_csum[15:8]; frame[51] = tcp_csum[7:0];

    if (tcp_flags[1]) host_tcp_seq += 1; // SYN
    else              host_tcp_seq += payload_len;

    send_ouch_rx_frame(frame, total_len);
  endtask

  /* Send SoupBinTCP 'S' wrapping an OUCH 'A' (Accepted, 66B) message to FPGA. */
  task automatic send_ouch_accepted(
    input logic [7:0]  tok[0:13],
    input logic [63:0] assigned_ref
  );
    byte unsigned sb[3 + 66];
    int sb_len = 1 + 66;
    for (int i = 0; i < 69; i++) sb[i] = 8'h00;
    sb[0] = sb_len[15:8]; sb[1] = sb_len[7:0];
    sb[2] = "S";
    sb[3] = "A";
    for (int i = 0; i < 14; i++) sb[3 + 9 + i] = tok[i];
    for (int i = 0; i < 8; i++)  sb[3 + 49 + i] = assigned_ref[8*(7-i) +: 8];
    send_tcp_segment(8'h18, sb, 69);
  endtask

  /* Send SoupBinTCP 'S' wrapping an OUCH 'E' (Executed, 40B) message to FPGA. */
  task automatic send_ouch_executed(
    input logic [7:0]  tok[0:13],
    input logic [31:0] exec_shares,
    input logic [31:0] exec_price
  );
    byte unsigned sb[3 + 40];
    int sb_len = 1 + 40;
    for (int i = 0; i < 43; i++) sb[i] = 8'h00;
    sb[0] = sb_len[15:8]; sb[1] = sb_len[7:0];
    sb[2] = "S";
    sb[3] = "E";
    for (int i = 0; i < 14; i++) sb[3 + 9 + i]  = tok[i];
    for (int i = 0; i < 4; i++)  sb[3 + 23 + i] = exec_shares[8*(3-i) +: 8];
    for (int i = 0; i < 4; i++)  sb[3 + 27 + i] = exec_price[8*(3-i) +: 8];
    send_tcp_segment(8'h18, sb, 43);
  endtask

  /* Wait for an outbound OUCH packet ('O', 'X', or 'U') from FPGA SFP2 TX. */
  task automatic wait_for_fpga_ouch_tx(
    output byte out_type,
    input  int  timeout_cycles
  );
    int waited = 0;
    out_type = 8'h00;
    while (waited < timeout_cycles) begin
      @(posedge clk);
      waited++;
      if (tx_frame_seen) begin
        // Ethernet(14) + IPv4(20) + TCP(20) = 54; SoupBinTCP[0..1]=len, [2]='U', [3]=OUCH type
        if (tx_cap_buf[12] == 8'h08 && tx_cap_buf[13] == 8'h00 &&
            tx_cap_buf[23] == 8'h06 && tx_cap_buf[56] == "U") begin
          out_type = tx_cap_buf[57];
          last_ouch_type = out_type;
          for (int i = 0; i < 14; i++) last_ouch_token[i] = tx_cap_buf[58 + i];
          if (out_type == "U") begin
            for (int i = 0; i < 14; i++) last_ouch_repl_token[i] = tx_cap_buf[72 + i];
            last_ouch_shares = {tx_cap_buf[86], tx_cap_buf[87], tx_cap_buf[88], tx_cap_buf[89]};
            last_ouch_price  = {tx_cap_buf[90], tx_cap_buf[91], tx_cap_buf[92], tx_cap_buf[93]};
            last_ouch_tif    = {tx_cap_buf[94], tx_cap_buf[95], tx_cap_buf[96], tx_cap_buf[97]};
          end else if (out_type == "O") begin
            last_ouch_shares = {tx_cap_buf[73], tx_cap_buf[74], tx_cap_buf[75], tx_cap_buf[76]};
            last_ouch_price  = {tx_cap_buf[85], tx_cap_buf[86], tx_cap_buf[87], tx_cap_buf[88]};
            last_ouch_tif    = {tx_cap_buf[89], tx_cap_buf[90], tx_cap_buf[91], tx_cap_buf[92]};
          end
          return;
        end
      end
    end
  endtask

  initial begin
    byte unsigned empty_pl[];
    byte          ouch_t;
    logic [7:0]   tok_copy[0:13];

    clk                   = 1'b0;
    rst_n                 = 1'b0;
    s_axis_itch_tdata     = '0;
    s_axis_itch_tkeep     = '0;
    s_axis_itch_tvalid    = 1'b0;
    s_axis_itch_tlast     = 1'b0;
    s_axis_ouch_rx_tdata  = '0;
    s_axis_ouch_rx_tkeep  = '0;
    s_axis_ouch_rx_tvalid = 1'b0;
    s_axis_ouch_rx_tlast  = 1'b0;
    m_axis_ouch_tx_tready = 1'b1;
    mold_seq              = 64'd1;
    host_tcp_seq          = 32'h1000_0000;
    host_tcp_ack          = 32'd0;
    empty_pl              = new[0];

    repeat (20) @(posedge clk);
    rst_n = 1'b1;
    repeat (20) @(posedge clk);

    // 1. Establish TCP session on SFP2 (SYN -> SYN-ACK -> ACK)
    send_tcp_segment(8'h02, empty_pl, 0);
    repeat (40) @(posedge clk);
    send_tcp_segment(8'h10, empty_pl, 0);
    repeat (20) @(posedge clk);

    // 2. Scenario 1: Build tight 1-tick spread ($180.25 bid x 150, $180.26 ask x 400)
    //    and generate aggressive buy executions lifting $180.26 -> triggers 0+ Bid Join!
    send_itch_add(48'd10_000, 64'd1001, "B", 32'd150, 32'd1_802_500);
    send_itch_add(48'd11_000, 64'd1002, "S", 32'd400, 32'd1_802_600);
    send_itch_exec(48'd12_000, 64'd1002, 32'd200); // +200 aggressive buy flow!

    wait_for_fpga_ouch_tx(ouch_t, 500);
    if (ouch_t != "O") $fatal(1, "Scenario 1: Expected OUCH Enter 'O', got 0x%02x", ouch_t);
    $display("[PASS] Scenario 1a: FPGA sniped Bid queue @ %0d (%0d sh)", last_ouch_price, last_ouch_shares);

    // Accept FPGA entry order, stack 500 backing shares behind it, then fill it!
    for (int i = 0; i < 14; i++) tok_copy[i] = last_ouch_token[i];
    send_ouch_accepted(tok_copy, 64'd9001);
    send_itch_add(48'd13_000, 64'd1003, "B", 32'd500, 32'd1_802_500);
    send_ouch_executed(tok_copy, 32'd100, 32'd1_802_500);

    // Expect FPGA to immediately post +1 tick profit Sell @ $180.26
    wait_for_fpga_ouch_tx(ouch_t, 500);
    if (ouch_t != "O" || last_ouch_price != 32'd1_802_600)
      $fatal(1, "Scenario 1b: Expected +1 tick profit OUCH 'O' @ 1802600, got %c @ %0d", ouch_t, last_ouch_price);
    $display("[PASS] Scenario 1b: FPGA posted +1 tick profit limit @ %0d", last_ouch_price);

    for (int i = 0; i < 14; i++) tok_copy[i] = last_ouch_token[i];
    send_ouch_accepted(tok_copy, 64'd9002);
    send_ouch_executed(tok_copy, 32'd100, 32'd1_802_600);
    repeat (50) @(posedge clk);
    if (trades_won_o != 32'd1 || position_shares_o != 0)
      $fatal(1, "Scenario 1c: Expected trades_won=1 pos=0, got won=%0d pos=%0d", trades_won_o, position_shares_o);
    $display("[PASS] Scenario 1c: +1 tick win recorded! trades_won=%0d", trades_won_o);

    // Wait out cooldown
    repeat (2000) @(posedge clk);

    // 3. Scenario 2: Enter again, fill, then collapse entry bid cushion -> Atomic Replace-IOC Scratch!
    // Reset book cleanly around $180.30 / $180.31
    send_itch_delete(48'd5_000_000, 64'd1001);
    send_itch_delete(48'd5_001_000, 64'd1002);
    send_itch_delete(48'd5_002_000, 64'd1003);
    send_itch_add(48'd5_010_000, 64'd2001, "B", 32'd150, 32'd1_803_000);
    send_itch_add(48'd5_011_000, 64'd2002, "S", 32'd400, 32'd1_803_100);
    send_itch_exec(48'd5_012_000, 64'd2002, 32'd200); // +200 buy flow

    wait_for_fpga_ouch_tx(ouch_t, 500);
    if (ouch_t != "O") $fatal(1, "Scenario 2a: Expected OUCH Enter 'O', got 0x%02x", ouch_t);

    for (int i = 0; i < 14; i++) tok_copy[i] = last_ouch_token[i];
    send_ouch_accepted(tok_copy, 64'd9003);
    send_itch_add(48'd5_013_000, 64'd2003, "B", 32'd400, 32'd1_803_000); // total 550 @ $180.30
    send_ouch_executed(tok_copy, 32'd100, 32'd1_803_000);

    // Capture the +1 tick profit limit order first
    wait_for_fpga_ouch_tx(ouch_t, 500);
    if (ouch_t != "O") $fatal(1, "Scenario 2b: Expected profit OUCH 'O', got 0x%02x", ouch_t);
    for (int i = 0; i < 14; i++) tok_copy[i] = last_ouch_token[i];
    send_ouch_accepted(tok_copy, 64'd9004);

    // Collapse Bid cushion at $180.30 from 550 down to 150 (<= CFG_SCRATCH_MIN=200)!
    send_itch_delete(48'd5_020_000, 64'd2003);

    wait_for_fpga_ouch_tx(ouch_t, 500);
    if (ouch_t != "U" || last_ouch_price != 32'd1_803_000 || last_ouch_tif != 32'd0)
      $fatal(1, "Scenario 2c: Expected Atomic Scratch Replace 'U' IOC @ 1803000, got %c @ %0d tif=%0d",
             ouch_t, last_ouch_price, last_ouch_tif);
    $display("[PASS] Scenario 2c: FPGA fired Atomic Replace-IOC Scratch ('U') @ %0d!", last_ouch_price);

    for (int i = 0; i < 14; i++) tok_copy[i] = last_ouch_repl_token[i];
    send_ouch_executed(tok_copy, 32'd100, 32'd1_803_000);
    repeat (50) @(posedge clk);
    if (trades_scratched_o != 32'd1 || position_shares_o != 0)
      $fatal(1, "Scenario 2d: Expected trades_scratched=1 pos=0, got scratched=%0d pos=%0d",
             trades_scratched_o, position_shares_o);
    $display("[PASS] Scenario 2d: 0-tick scratch recorded! trades_scratched=%0d", trades_scratched_o);

    // 4. Scenario 3: Stock Trading Halt ('H') asserts trading_halted_o
    send_itch_trading_action(48'd6_000_000, "H");
    repeat (30) @(posedge clk);
    if (!trading_halted_o)
      $fatal(1, "Scenario 3: Expected trading_halted_o == 1 after ITCH 'H' Halt!");
    $display("[PASS] Scenario 3: Trading Halt kill-switch verified!");

    $display("=== ALL END-TO-END HFT SYSTEM TESTS PASSED ===");
    $finish;
  end

endmodule
