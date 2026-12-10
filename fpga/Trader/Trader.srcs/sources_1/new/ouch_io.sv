`timescale 1ns / 1ps
/*
 * Point-to-point 10GbE Ethernet + ARP + IPv4 + TCP + SoupBinTCP + NASDAQ OUCH 4.2
 * hardware I/O engine (64-bit AXI-Stream @ 156.25 MHz).
 *
 * Handles ARP replies, passive/direct TCP session tracking with exact RFC 1071
 * IPv4 & TCP checksums, multi-packet SoupBinTCP stream framing, heartbeat replies,
 * pre-warmed OUCH 4.2 order templates ('O', 'X', 'U'), and inbound OUCH 4.2 parsing.
 */

module ouch_io
  import hft_pkg::*;
(
  input  logic         clk,
  input  logic         rst_n,
  input  logic [47:0]  cfg_local_mac_i,
  input  logic [47:0]  cfg_remote_mac_i,
  input  logic [31:0]  cfg_local_ip_i,
  input  logic [31:0]  cfg_remote_ip_i,
  input  logic [15:0]  cfg_local_port_i,
  input  logic [15:0]  cfg_remote_port_i,
  input  logic [63:0]  cfg_stock_symbol_i,
  input  ouch_tx_cmd_t ouch_tx_i,
  output logic         ouch_tx_ready_o,
  output ouch_rx_evt_t ouch_rx_o,
  output logic         tcp_established_o,
  input  logic [63:0]  s_axis_rx_tdata,
  input  logic [7:0]   s_axis_rx_tkeep,
  input  logic         s_axis_rx_tvalid,
  input  logic         s_axis_rx_tlast,
  output logic         s_axis_rx_tready,
  output logic [63:0]  m_axis_tx_tdata,
  output logic [7:0]   m_axis_tx_tkeep,
  output logic         m_axis_tx_tvalid,
  output logic         m_axis_tx_tlast,
  input  logic         m_axis_tx_tready
);

  localparam logic [15:0] ETH_TYPE_IPV4 = 16'h0800;
  localparam logic [15:0] ETH_TYPE_ARP  = 16'h0806;
  localparam logic [7:0]  IP_PROTO_TCP  = 8'h06;

  localparam logic [7:0]  TCP_FLAG_FIN  = 8'h01;
  localparam logic [7:0]  TCP_FLAG_SYN  = 8'h02;
  localparam logic [7:0]  TCP_FLAG_RST  = 8'h04;
  localparam logic [7:0]  TCP_FLAG_PSH  = 8'h08;
  localparam logic [7:0]  TCP_FLAG_ACK  = 8'h10;

  localparam logic [79:0] TOKEN_PREFIX  = 80'h5433_4846_5430_3030_3030; // "T3HFT00000"
  localparam logic [31:0] FIRM_ID       = 32'h5433_4846;                // "T3HF"
  localparam logic [31:0] TIF_DAY       = 32'd99999;

  typedef logic [111:0][7:0] tx_frame_t;

  typedef struct packed {
    logic [7:0]  msg_type;  // OUCH [0]
    logic [31:0] token;     // OUCH [19..22]
    logic [31:0] shares;    // OUCH [23..26]
    logic [31:0] price;     // OUCH [27..30]
    logic [63:0] order_ref; // OUCH [49..56]
  } ouch_rx_fields_t;

  typedef enum logic {
    SOUP_HDR     = 1'b0,
    SOUP_PAYLOAD = 1'b1
  } soup_state_e;

  /* Fold a 24-bit unsigned sum into its negated 16-bit RFC 1071 1's-complement checksum. */
  function automatic logic [15:0] fold_ones_comp16(input logic [23:0] sum_in);
    logic [16:0] s1;
    logic [15:0] s2;
    s1 = {1'b0, sum_in[15:0]} + {9'd0, sum_in[23:16]};
    s2 = s1[15:0] + {15'd0, s1[16]};
    return ~s2;
  endfunction

  /* Compute the 8-bit AXI-Stream byte-enable mask from remaining frame byte count. */
  function automatic logic [7:0] keep_from_rem(input logic [7:0] rem_bytes);
    case (rem_bytes)
      8'd0:    return 8'h00;
      8'd1:    return 8'h01;
      8'd2:    return 8'h03;
      8'd3:    return 8'h07;
      8'd4:    return 8'h0F;
      8'd5:    return 8'h1F;
      8'd6:    return 8'h3F;
      8'd7:    return 8'h7F;
      default: return 8'hFF;
    endcase
  endfunction

  /* Count valid byte lanes in an AXI-Stream tkeep mask. */
  function automatic logic [3:0] count_keep_lanes(input logic [7:0] keep);
    logic [3:0] cnt;
    cnt = 4'd0;
    for (int i = 0; i < 8; i++) begin
      if (keep[i]) begin
        cnt = cnt + 4'd1;
      end
    end
    return cnt;
  endfunction

  /* Write a 14-byte OUCH order token ("T3HFT00000" + BE32 token) at wire offset base. */
  function automatic tx_frame_t put_token14(
    input tx_frame_t   f_in,
    input int unsigned base,
    input logic [31:0] tok
  );
    tx_frame_t f;
    f = f_in;
    for (int i = 0; i < 10; i++) begin
      f[base + i] = TOKEN_PREFIX[(9 - i) * 8 +: 8];
    end
    f[base + 10] = tok[31:24];
    f[base + 11] = tok[23:16];
    f[base + 12] = tok[15:8];
    f[base + 13] = tok[7:0];
    return f;
  endfunction

  /* Build a 42-byte Ethernet + IPv4 ARP Reply frame. */
  function automatic tx_frame_t build_arp_reply(
    input logic [47:0] local_mac,
    input logic [31:0] local_ip,
    input logic [47:0] target_mac,
    input logic [31:0] target_ip
  );
    tx_frame_t f;
    f = '0;
    for (int i = 0; i < 6; i++) begin
      f[i]      = target_mac[(5 - i) * 8 +: 8];
      f[6 + i]  = local_mac[(5 - i) * 8 +: 8];
      f[22 + i] = local_mac[(5 - i) * 8 +: 8];
      f[32 + i] = target_mac[(5 - i) * 8 +: 8];
    end
    f[12] = ETH_TYPE_ARP[15:8];
    f[13] = ETH_TYPE_ARP[7:0];
    f[15] = 8'h01; // HTYPE = 1 (Ethernet)
    f[16] = ETH_TYPE_IPV4[15:8];
    f[17] = ETH_TYPE_IPV4[7:0];
    f[18] = 8'h06; // HLEN = 6
    f[19] = 8'h04; // PLEN = 4
    f[21] = 8'h02; // OPER = 2 (ARP Reply)
    for (int i = 0; i < 4; i++) begin
      f[28 + i] = local_ip[(3 - i) * 8 +: 8];
      f[38 + i] = target_ip[(3 - i) * 8 +: 8];
    end
    return f;
  endfunction

  /* Build the 54-byte Ethernet + IPv4 (20B) + TCP (20B) header prefix with zeroed checksums. */
  function automatic tx_frame_t build_tcp_ip_hdr(
    input logic [47:0] src_mac,
    input logic [47:0] dst_mac,
    input logic [31:0] src_ip,
    input logic [31:0] dst_ip,
    input logic [15:0] src_port,
    input logic [15:0] dst_port,
    input logic [15:0] ip_id_val,
    input logic [15:0] tcp_payload_bytes,
    input logic [31:0] seq_num,
    input logic [31:0] ack_num,
    input logic [7:0]  tcp_flags
  );
    tx_frame_t   f;
    logic [15:0] ip_tot_len;
    f          = '0;
    ip_tot_len = 16'd40 + tcp_payload_bytes;
    for (int i = 0; i < 6; i++) begin
      f[i]     = dst_mac[(5 - i) * 8 +: 8];
      f[6 + i] = src_mac[(5 - i) * 8 +: 8];
    end
    f[12] = ETH_TYPE_IPV4[15:8];
    f[13] = ETH_TYPE_IPV4[7:0];
    f[14] = 8'h45;
    f[16] = ip_tot_len[15:8];
    f[17] = ip_tot_len[7:0];
    f[18] = ip_id_val[15:8];
    f[19] = ip_id_val[7:0];
    f[20] = 8'h40; // Don't Fragment
    f[22] = 8'd64; // TTL
    f[23] = IP_PROTO_TCP;
    for (int i = 0; i < 4; i++) begin
      f[26 + i] = src_ip[(3 - i) * 8 +: 8];
      f[30 + i] = dst_ip[(3 - i) * 8 +: 8];
      f[38 + i] = seq_num[(3 - i) * 8 +: 8];
      f[42 + i] = ack_num[(3 - i) * 8 +: 8];
    end
    f[34] = src_port[15:8];
    f[35] = src_port[7:0];
    f[36] = dst_port[15:8];
    f[37] = dst_port[7:0];
    f[46] = 8'h50; // Data offset = 5 (20B)
    f[47] = tcp_flags;
    f[48] = 8'hFF; // Window = 65535
    f[49] = 8'hFF;
    return f;
  endfunction

  /* Populate SoupBinTCP 'U' + OUCH 4.2 Enter Order ('O', 49B) payload onto a TCP header frame. */
  function automatic tx_frame_t populate_ouch_enter(
    input tx_frame_t   f_hdr,
    input logic        is_ioc,
    input side_e       side,
    input logic [31:0] shares,
    input logic [31:0] price,
    input logic [31:0] new_token,
    input logic [63:0] stock_sym
  );
    tx_frame_t   f;
    logic [31:0] tif;
    f     = f_hdr;
    tif   = is_ioc ? 32'd0 : TIF_DAY;
    f[54] = 8'h00;
    f[55] = 8'd50; // SoupBinTCP length = 1 + 49
    f[56] = "U";
    f[57] = "O";
    f     = put_token14(f, 58, new_token);
    f[72] = (side == SIDE_BID) ? "B" : "S";
    for (int i = 0; i < 4; i++) begin
      f[73 + i] = shares[(3 - i) * 8 +: 8];
      f[85 + i] = price[(3 - i) * 8 +: 8];
      f[89 + i] = tif[(3 - i) * 8 +: 8];
      f[93 + i] = FIRM_ID[(3 - i) * 8 +: 8];
    end
    for (int i = 0; i < 8; i++) begin
      f[77 + i] = stock_sym[(7 - i) * 8 +: 8];
    end
    f[97]  = is_ioc ? "N" : "Y";
    f[98]  = "P";
    f[99]  = "N";
    f[104] = "N";
    f[105] = "R";
    return f;
  endfunction

  /* Populate SoupBinTCP 'U' + OUCH 4.2 Cancel Order ('X', 19B) payload onto a TCP header frame. */
  function automatic tx_frame_t populate_ouch_cancel(
    input tx_frame_t   f_hdr,
    input logic [31:0] orig_token
  );
    tx_frame_t f;
    f     = f_hdr;
    f[54] = 8'h00;
    f[55] = 8'd20; // SoupBinTCP length = 1 + 19
    f[56] = "U";
    f[57] = "X";
    f     = put_token14(f, 58, orig_token);
    return f;
  endfunction

  /* Populate SoupBinTCP 'U' + OUCH 4.2 Replace Order ('U', 47B) payload onto a TCP header frame. */
  function automatic tx_frame_t populate_ouch_replace(
    input tx_frame_t   f_hdr,
    input logic [31:0] orig_token,
    input logic [31:0] new_token,
    input logic [31:0] shares,
    input logic [31:0] price
  );
    tx_frame_t f;
    f     = f_hdr;
    f[54] = 8'h00;
    f[55] = 8'd48; // SoupBinTCP length = 1 + 47
    f[56] = "U";
    f[57] = "U";
    f     = put_token14(f, 58, orig_token);
    f     = put_token14(f, 72, new_token);
    for (int i = 0; i < 4; i++) begin
      f[86 + i] = shares[(3 - i) * 8 +: 8];
      f[90 + i] = price[(3 - i) * 8 +: 8];
    end
    f[98] = "N";
    f[99] = "N";
    return f;
  endfunction

  /* Update captured inbound OUCH 4.2 fields as payload bytes stream past. */
  function automatic ouch_rx_fields_t capture_ouch_byte(
    input ouch_rx_fields_t cur,
    input logic [15:0]     mpos,
    input logic [7:0]      bval
  );
    ouch_rx_fields_t nxt;
    nxt = cur;
    case (mpos)
      16'd0:  nxt.msg_type         = bval;
      16'd19: nxt.token[31:24]     = bval;
      16'd20: nxt.token[23:16]     = bval;
      16'd21: nxt.token[15:8]      = bval;
      16'd22: nxt.token[7:0]       = bval;
      16'd23: nxt.shares[31:24]    = bval;
      16'd24: nxt.shares[23:16]    = bval;
      16'd25: nxt.shares[15:8]     = bval;
      16'd26: nxt.shares[7:0]      = bval;
      16'd27: nxt.price[31:24]     = bval;
      16'd28: nxt.price[23:16]     = bval;
      16'd29: nxt.price[15:8]      = bval;
      16'd30: nxt.price[7:0]       = bval;
      16'd49: nxt.order_ref[63:56] = bval;
      16'd50: nxt.order_ref[55:48] = bval;
      16'd51: nxt.order_ref[47:40] = bval;
      16'd52: nxt.order_ref[39:32] = bval;
      16'd53: nxt.order_ref[31:24] = bval;
      16'd54: nxt.order_ref[23:16] = bval;
      16'd55: nxt.order_ref[15:8]  = bval;
      16'd56: nxt.order_ref[7:0]   = bval;
      default: ;
    endcase
    return nxt;
  endfunction

  /* Decode a completed inbound OUCH 4.2 payload into an ouch_rx_evt_t pulse. */
  function automatic ouch_rx_evt_t decode_ouch_msg(
    input ouch_rx_fields_t fld,
    input logic [15:0]     msg_len
  );
    ouch_rx_evt_t evt;
    evt = '0;
    case (fld.msg_type)
      "A": if (msg_len >= 16'd57) begin
        evt.valid     = 1'b1;
        evt.evt       = OUCH_EVT_ACCEPTED;
        evt.token     = fld.token;
        evt.order_ref = fld.order_ref;
      end
      "U": if (msg_len >= 16'd57) begin
        evt.valid     = 1'b1;
        evt.evt       = OUCH_EVT_REPLACED;
        evt.token     = fld.token;
        evt.order_ref = fld.order_ref;
      end
      "E": if (msg_len >= 16'd31) begin
        evt.valid       = 1'b1;
        evt.evt         = OUCH_EVT_EXECUTED;
        evt.token       = fld.token;
        evt.exec_shares = fld.shares;
        evt.exec_price  = fld.price;
      end
      "C": if (msg_len >= 16'd27) begin
        evt.valid       = 1'b1;
        evt.evt         = OUCH_EVT_CANCELED;
        evt.token       = fld.token;
        evt.exec_shares = fld.shares;
      end
      "J": if (msg_len >= 16'd23) begin
        evt.valid = 1'b1;
        evt.evt   = OUCH_EVT_REJECTED;
        evt.token = fld.token;
      end
      default: evt = '0;
    endcase
    return evt;
  endfunction

  /* Suppress unused warning on price_idx (raw Price(4) is supplied directly in ouch_tx_i.price). */
  logic _unused_ok;
  assign _unused_ok = &{1'b0, ouch_tx_i.price_idx};

  assign s_axis_rx_tready = 1'b1;

  // =========================================================================
  // RX Stage 1: L2 Ethernet / ARP / IPv4 / TCP Header Filter & Payload Slicer
  // =========================================================================
  logic [15:0]      rx_byte_pos;
  logic [47:0]      rx_eth_src_mac;
  logic             rx_is_arp;
  logic             rx_is_ipv4;

  logic             rx_arp_hdr_ok;
  logic [47:0]      rx_arp_sha;
  logic [31:0]      rx_arp_spa;
  logic [15:0]      rx_arp_tpa_hi;
  logic             rx_arp_matched;

  logic [15:0]      rx_ip_hdr_end;
  logic [15:0]      rx_ip_pkt_end;
  logic             rx_ip_ok;
  logic [31:0]      rx_ip_src;
  logic [15:0]      rx_ip_dst_hi;

  logic [13:0][7:0] rx_tcp_hdr;
  logic             rx_tcp_hdr_done;
  logic             rx_tcp_valid;
  logic [15:0]      rx_tcp_sport;
  logic [31:0]      rx_tcp_seq;
  logic [7:0]       rx_tcp_flags;
  logic [15:0]      rx_tcp_pay_start;

  logic             arp_rx_pulse;
  logic [47:0]      arp_rx_mac;
  logic [31:0]      arp_rx_ip;

  logic             tcp_syn_pulse;
  logic             tcp_ack_req_s1;
  logic             tcp_ack_req_s2;
  logic             stage1_pay_valid;
  logic [63:0]      stage1_pay_bytes;
  logic [3:0]       stage1_pay_cnt;
  logic             stage1_stream_rst;

  logic             arp_peer_valid;
  logic [47:0]      arp_peer_mac;
  logic [31:0]      arp_peer_ip;

  logic             tcp_peer_valid;
  logic [47:0]      tcp_peer_mac;
  logic [31:0]      tcp_peer_ip;
  logic [15:0]      tcp_peer_port;

  logic [31:0]      rx_nxt;

  // Combinational Beat Inspection Signals
  logic [7:0]       rx_lane [0:7];
  logic [15:0]      rx_frame_end_pos;
  logic             rx_arp_hit_comb;
  logic [13:0][7:0] rx_tcp_hdr_comb;
  logic             rx_tcp_hdr_hit_comb;
  logic [15:0]      rx_tcp_sport_comb;
  logic [15:0]      rx_tcp_dport_comb;
  logic [31:0]      rx_tcp_seq_comb;
  logic [3:0]       rx_tcp_doff_comb;
  logic [7:0]       rx_tcp_flags_comb;
  logic [15:0]      rx_tcp_pay_start_comb;
  logic [2:0]       pay_first_lane;
  logic [3:0]       pay_lane_cnt;
  logic             pay_first_found;

  always_comb begin
    logic [15:0] pos;
    logic [3:0]  rel;

    for (int i = 0; i < 8; i++) begin
      rx_lane[i] = s_axis_rx_tdata[i * 8 +: 8];
    end
    rx_frame_end_pos      = rx_byte_pos + {12'd0, count_keep_lanes(s_axis_rx_tkeep)};
    rx_arp_hit_comb       = rx_is_arp && (rx_byte_pos == 16'd40) && rx_arp_hdr_ok &&
                            (&s_axis_rx_tkeep[1:0]) &&
                            ({rx_arp_tpa_hi, rx_lane[0], rx_lane[1]} == cfg_local_ip_i);

    rx_tcp_hdr_comb       = rx_tcp_hdr;
    rx_tcp_hdr_hit_comb   = 1'b0;
    pos                   = 16'd0;
    rel                   = 4'd0;
    if (rx_is_ipv4 && rx_ip_ok && !rx_tcp_hdr_done) begin
      for (int i = 0; i < 8; i++) begin
        pos = rx_byte_pos + 16'(unsigned'(i));
        if (s_axis_rx_tkeep[i] && (pos >= rx_ip_hdr_end) && (pos < (rx_ip_hdr_end + 16'd14))) begin
          rel                  = 4'(pos - rx_ip_hdr_end);
          rx_tcp_hdr_comb[rel] = rx_lane[i];
          if (rel == 4'd13) begin
            rx_tcp_hdr_hit_comb = 1'b1;
          end
        end
      end
    end
    rx_tcp_sport_comb     = {rx_tcp_hdr_comb[0], rx_tcp_hdr_comb[1]};
    rx_tcp_dport_comb     = {rx_tcp_hdr_comb[2], rx_tcp_hdr_comb[3]};
    rx_tcp_seq_comb       = {rx_tcp_hdr_comb[4], rx_tcp_hdr_comb[5], rx_tcp_hdr_comb[6], rx_tcp_hdr_comb[7]};
    rx_tcp_doff_comb      = rx_tcp_hdr_comb[12][7:4];
    rx_tcp_flags_comb     = rx_tcp_hdr_comb[13];
    rx_tcp_pay_start_comb = rx_ip_hdr_end + {10'd0, rx_tcp_doff_comb, 2'b00};

    pay_first_lane        = 3'd0;
    pay_lane_cnt          = 4'd0;
    pay_first_found       = 1'b0;
    if (rx_is_ipv4 && rx_ip_ok && rx_tcp_hdr_done && rx_tcp_valid &&
        ((rx_tcp_flags & (TCP_FLAG_SYN | TCP_FLAG_RST)) == 8'h00)) begin
      for (int i = 0; i < 8; i++) begin
        pos = rx_byte_pos + 16'(unsigned'(i));
        if (s_axis_rx_tkeep[i] && (pos >= rx_tcp_pay_start) && (pos < rx_ip_pkt_end)) begin
          pay_lane_cnt = pay_lane_cnt + 4'd1;
          if (!pay_first_found) begin
            pay_first_lane  = 3'(unsigned'(i));
            pay_first_found = 1'b1;
          end
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rx_byte_pos       <= 16'd0;
      rx_eth_src_mac    <= 48'd0;
      rx_is_arp         <= 1'b0;
      rx_is_ipv4        <= 1'b0;
      rx_arp_hdr_ok     <= 1'b0;
      rx_arp_sha        <= 48'd0;
      rx_arp_spa        <= 32'd0;
      rx_arp_tpa_hi     <= 16'd0;
      rx_arp_matched    <= 1'b0;
      rx_ip_hdr_end     <= 16'd34;
      rx_ip_pkt_end     <= 16'd0;
      rx_ip_ok          <= 1'b0;
      rx_ip_src         <= 32'd0;
      rx_ip_dst_hi      <= 16'd0;
      rx_tcp_hdr        <= '0;
      rx_tcp_hdr_done   <= 1'b0;
      rx_tcp_valid      <= 1'b0;
      rx_tcp_sport      <= 16'd0;
      rx_tcp_seq        <= 32'd0;
      rx_tcp_flags      <= 8'd0;
      rx_tcp_pay_start  <= 16'd54;
      arp_rx_pulse      <= 1'b0;
      arp_rx_mac        <= 48'd0;
      arp_rx_ip         <= 32'd0;
      tcp_syn_pulse     <= 1'b0;
      tcp_ack_req_s1    <= 1'b0;
      tcp_ack_req_s2    <= 1'b0;
      stage1_pay_valid  <= 1'b0;
      stage1_pay_bytes  <= 64'd0;
      stage1_pay_cnt    <= 4'd0;
      stage1_stream_rst <= 1'b0;
      arp_peer_valid    <= 1'b0;
      arp_peer_mac      <= 48'd0;
      arp_peer_ip       <= 32'd0;
      tcp_peer_valid    <= 1'b0;
      tcp_peer_mac      <= 48'd0;
      tcp_peer_ip       <= 32'd0;
      tcp_peer_port     <= 16'd0;
      rx_nxt            <= 32'd0;
      tcp_established_o <= 1'b0;
    end else begin
      arp_rx_pulse      <= 1'b0;
      tcp_syn_pulse     <= 1'b0;
      tcp_ack_req_s1    <= 1'b0;
      tcp_ack_req_s2    <= tcp_ack_req_s1;
      stage1_pay_valid  <= 1'b0;
      stage1_pay_cnt    <= 4'd0;
      stage1_stream_rst <= 1'b0;

      if (s_axis_rx_tvalid) begin
        if (rx_byte_pos == 16'd0) begin
          rx_eth_src_mac[47:32] <= {rx_lane[6], rx_lane[7]};
          rx_is_arp             <= 1'b0;
          rx_is_ipv4            <= 1'b0;
          rx_arp_hdr_ok         <= 1'b0;
          rx_arp_matched        <= 1'b0;
          rx_ip_ok              <= 1'b0;
          rx_tcp_hdr_done       <= 1'b0;
          rx_tcp_valid          <= 1'b0;
        end else if (rx_byte_pos == 16'd8) begin
          rx_eth_src_mac <= {rx_eth_src_mac[47:32], rx_lane[0], rx_lane[1], rx_lane[2], rx_lane[3]};
          if ((&s_axis_rx_tkeep[7:0]) && ({rx_lane[4], rx_lane[5]} == ETH_TYPE_ARP)) begin
            rx_is_arp     <= 1'b1;
            rx_arp_hdr_ok <= ({rx_lane[6], rx_lane[7]} == 16'h0001);
          end else if ((&s_axis_rx_tkeep[7:0]) && ({rx_lane[4], rx_lane[5]} == ETH_TYPE_IPV4) &&
                       (rx_lane[6][7:4] == 4'd4) && (rx_lane[6][3:0] >= 4'd5)) begin
            rx_is_ipv4    <= 1'b1;
            rx_ip_hdr_end <= 16'd14 + {10'd0, rx_lane[6][3:0], 2'b00};
            rx_ip_ok      <= 1'b1;
          end
        end else if (rx_is_arp) begin
          if (rx_byte_pos == 16'd16) begin
            if (!(&s_axis_rx_tkeep[7:0]) ||
                ({rx_lane[0], rx_lane[1]} != ETH_TYPE_IPV4) ||
                (rx_lane[2] != 8'h06) ||
                (rx_lane[3] != 8'h04) ||
                ({rx_lane[4], rx_lane[5]} != 16'h0001)) begin
              rx_arp_hdr_ok <= 1'b0;
            end
            rx_arp_sha[47:32] <= {rx_lane[6], rx_lane[7]};
          end else if (rx_byte_pos == 16'd24) begin
            if (!(&s_axis_rx_tkeep[7:0])) begin
              rx_arp_hdr_ok <= 1'b0;
            end
            rx_arp_sha[31:0] <= {rx_lane[0], rx_lane[1], rx_lane[2], rx_lane[3]};
            rx_arp_spa       <= {rx_lane[4], rx_lane[5], rx_lane[6], rx_lane[7]};
          end else if (rx_byte_pos == 16'd32) begin
            if (!(&s_axis_rx_tkeep[7:0])) begin
              rx_arp_hdr_ok <= 1'b0;
            end
            rx_arp_tpa_hi <= {rx_lane[6], rx_lane[7]};
          end else if (rx_arp_hit_comb) begin
            rx_arp_matched <= 1'b1;
          end
        end else if (rx_is_ipv4 && rx_ip_ok) begin
          if (rx_byte_pos == 16'd16) begin
            rx_ip_pkt_end <= 16'd14 + {rx_lane[0], rx_lane[1]};
            if (!(&s_axis_rx_tkeep[7:0]) ||
                (rx_lane[7] != IP_PROTO_TCP) ||
                ((16'd14 + {rx_lane[0], rx_lane[1]}) < (rx_ip_hdr_end + 16'd20))) begin
              rx_ip_ok <= 1'b0;
            end
          end else if (rx_byte_pos == 16'd24) begin
            if (!(&s_axis_rx_tkeep[7:0])) begin
              rx_ip_ok <= 1'b0;
            end
            rx_ip_src    <= {rx_lane[2], rx_lane[3], rx_lane[4], rx_lane[5]};
            rx_ip_dst_hi <= {rx_lane[6], rx_lane[7]};
          end else if (rx_byte_pos == 16'd32) begin
            if (!(&s_axis_rx_tkeep[1:0]) ||
                (({rx_ip_dst_hi, rx_lane[0], rx_lane[1]} != cfg_local_ip_i) &&
                 (cfg_local_ip_i != 32'd0))) begin
              rx_ip_ok <= 1'b0;
            end
          end

          if (!rx_tcp_hdr_done) begin
            rx_tcp_hdr <= rx_tcp_hdr_comb;
            if (rx_tcp_hdr_hit_comb) begin
              rx_tcp_hdr_done  <= 1'b1;
              rx_tcp_sport     <= rx_tcp_sport_comb;
              rx_tcp_seq       <= rx_tcp_seq_comb;
              rx_tcp_flags     <= rx_tcp_flags_comb;
              rx_tcp_pay_start <= rx_tcp_pay_start_comb;
              if (((rx_tcp_dport_comb == cfg_local_port_i) || (cfg_local_port_i == 16'd0)) &&
                  (rx_tcp_doff_comb >= 4'd5) && (rx_ip_pkt_end >= rx_tcp_pay_start_comb)) begin
                rx_tcp_valid <= 1'b1;
              end
            end
          end

          if (pay_lane_cnt != 4'd0) begin
            stage1_pay_valid <= 1'b1;
            stage1_pay_bytes <= s_axis_rx_tdata >> {pay_first_lane, 3'b000};
            stage1_pay_cnt   <= pay_lane_cnt;
          end
        end

        if (s_axis_rx_tlast) begin
          rx_byte_pos <= 16'd0;
          if (rx_is_arp && (rx_arp_matched || rx_arp_hit_comb)) begin
            arp_rx_pulse   <= 1'b1;
            arp_rx_mac     <= rx_arp_sha;
            arp_rx_ip      <= rx_arp_spa;
            arp_peer_valid <= 1'b1;
            arp_peer_mac   <= rx_arp_sha;
            arp_peer_ip    <= rx_arp_spa;
          end else if (rx_is_ipv4 && rx_ip_ok && rx_tcp_hdr_done && rx_tcp_valid &&
                       (rx_frame_end_pos >= rx_ip_pkt_end)) begin
            if ((rx_tcp_flags & TCP_FLAG_RST) != 8'h00) begin
              tcp_established_o <= 1'b0;
              stage1_stream_rst <= 1'b1;
            end else begin
              tcp_peer_valid <= 1'b1;
              tcp_peer_mac   <= rx_eth_src_mac;
              tcp_peer_ip    <= rx_ip_src;
              tcp_peer_port  <= rx_tcp_sport;
              if ((rx_tcp_flags & TCP_FLAG_SYN) != 8'h00) begin
                rx_nxt            <= rx_tcp_seq + 32'd1 + {16'd0, rx_ip_pkt_end - rx_tcp_pay_start};
                stage1_stream_rst <= 1'b1;
                if ((rx_tcp_flags & TCP_FLAG_ACK) != 8'h00) begin
                  tcp_established_o <= 1'b1;
                  tcp_ack_req_s1    <= 1'b1;
                end else begin
                  tcp_syn_pulse <= 1'b1;
                end
              end else if ((rx_tcp_flags & TCP_FLAG_FIN) != 8'h00) begin
                rx_nxt            <= rx_tcp_seq + 32'd1 + {16'd0, rx_ip_pkt_end - rx_tcp_pay_start};
                tcp_established_o <= 1'b0;
                tcp_ack_req_s1    <= 1'b1;
              end else begin
                if (((rx_tcp_flags & TCP_FLAG_ACK) != 8'h00) || (rx_ip_pkt_end != rx_tcp_pay_start)) begin
                  tcp_established_o <= 1'b1;
                end
                if (rx_ip_pkt_end != rx_tcp_pay_start) begin
                  rx_nxt         <= rx_tcp_seq + {16'd0, rx_ip_pkt_end - rx_tcp_pay_start};
                  tcp_ack_req_s1 <= 1'b1;
                end
              end
            end
          end
        end else begin
          rx_byte_pos <= rx_byte_pos + 16'd8;
        end
      end
    end
  end

  // =========================================================================
  // RX Stage 2: Streaming SoupBinTCP Framing & OUCH 4.2 Decoder
  // =========================================================================
  logic [31:0][7:0] sbuf;
  logic [5:0]       sbuf_cnt;
  soup_state_e      soup_state;
  logic [7:0]       soup_type_r;
  logic [15:0]      ouch_rem_r;
  logic [15:0]      ouch_pos_r;
  ouch_rx_fields_t  ouch_fld_r;
  logic             soup_hb_pulse;

  logic [31:0][7:0] comb_buf;
  logic [5:0]       comb_cnt;
  logic [5:0]       soup_consume_comb;
  soup_state_e      soup_state_nxt;
  logic [7:0]       soup_type_nxt;
  logic [15:0]      ouch_rem_nxt;
  logic [15:0]      ouch_pos_nxt;
  ouch_rx_fields_t  ouch_fld_nxt;
  ouch_rx_evt_t     ouch_rx_nxt;
  logic             soup_hb_nxt;
  logic [31:0][7:0] sbuf_shifted_comb;

  always_comb begin
    logic [5:0]  dst_idx;
    logic [15:0] pkt_len;
    logic [5:0]  max_avail;
    logic [15:0] step16;
    logic [6:0]  src_idx;

    comb_buf = sbuf;
    comb_cnt = sbuf_cnt;
    dst_idx  = 6'd0;
    if (stage1_pay_valid) begin
      comb_cnt = sbuf_cnt + {2'd0, stage1_pay_cnt};
      for (int i = 0; i < 8; i++) begin
        if (4'(unsigned'(i)) < stage1_pay_cnt) begin
          dst_idx = sbuf_cnt + 6'(unsigned'(i));
          if (dst_idx < 6'd32) begin
            comb_buf[dst_idx[4:0]] = stage1_pay_bytes[i * 8 +: 8];
          end
        end
      end
    end

    soup_consume_comb = 6'd0;
    soup_state_nxt    = soup_state;
    soup_type_nxt     = soup_type_r;
    ouch_rem_nxt      = ouch_rem_r;
    ouch_pos_nxt      = ouch_pos_r;
    ouch_fld_nxt      = ouch_fld_r;
    ouch_rx_nxt       = '0;
    soup_hb_nxt       = 1'b0;
    pkt_len           = {comb_buf[0], comb_buf[1]};
    max_avail         = (comb_cnt > 6'd16) ? 6'd16 : comb_cnt;
    step16            = (ouch_rem_r < {10'd0, max_avail}) ? ouch_rem_r : {10'd0, max_avail};

    if (soup_state == SOUP_HDR) begin
      if ((comb_cnt >= 6'd2) && (pkt_len == 16'd0)) begin
        soup_consume_comb = 6'd2;
      end else if (comb_cnt >= 6'd3) begin
        soup_consume_comb = 6'd3;
        if (pkt_len == 16'd1) begin
          if (comb_buf[2] == "H") begin
            soup_hb_nxt = 1'b1;
          end
        end else begin
          soup_state_nxt = SOUP_PAYLOAD;
          soup_type_nxt  = comb_buf[2];
          ouch_rem_nxt   = pkt_len - 16'd1;
          ouch_pos_nxt   = 16'd0;
          ouch_fld_nxt   = '0;
        end
      end
    end else if (comb_cnt != 6'd0) begin
      soup_consume_comb = step16[5:0];
      for (int k = 0; k < 16; k++) begin
        if (16'(unsigned'(k)) < step16) begin
          ouch_fld_nxt = capture_ouch_byte(ouch_fld_nxt, ouch_pos_r + 16'(unsigned'(k)), comb_buf[k]);
        end
      end
      if (ouch_rem_r == step16) begin
        soup_state_nxt = SOUP_HDR;
        ouch_rem_nxt   = 16'd0;
        ouch_pos_nxt   = 16'd0;
        if ((soup_type_r == "S") || (soup_type_r == "U")) begin
          ouch_rx_nxt = decode_ouch_msg(ouch_fld_nxt, ouch_pos_r + step16);
        end
      end else begin
        ouch_rem_nxt = ouch_rem_r - step16;
        ouch_pos_nxt = ouch_pos_r + step16;
      end
    end

    sbuf_shifted_comb = '0;
    src_idx           = 7'd0;
    for (int j = 0; j < 32; j++) begin
      src_idx = 7'(unsigned'(j)) + {1'b0, soup_consume_comb};
      if (src_idx < {1'b0, comb_cnt}) begin
        sbuf_shifted_comb[j] = comb_buf[src_idx[4:0]];
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n || stage1_stream_rst) begin
      sbuf          <= '0;
      sbuf_cnt      <= 6'd0;
      soup_state    <= SOUP_HDR;
      soup_type_r   <= 8'd0;
      ouch_rem_r    <= 16'd0;
      ouch_pos_r    <= 16'd0;
      ouch_fld_r    <= '0;
      ouch_rx_o     <= '0;
      soup_hb_pulse <= 1'b0;
    end else begin
      sbuf          <= sbuf_shifted_comb;
      sbuf_cnt      <= comb_cnt - soup_consume_comb;
      soup_state    <= soup_state_nxt;
      soup_type_r   <= soup_type_nxt;
      ouch_rem_r    <= ouch_rem_nxt;
      ouch_pos_r    <= ouch_pos_nxt;
      ouch_fld_r    <= ouch_fld_nxt;
      ouch_rx_o     <= ouch_rx_nxt;
      soup_hb_pulse <= soup_hb_nxt;
    end
  end

  // =========================================================================
  // TX Path: Arbiter, Pre-Warmed Packet Builder & 2-Stage RFC 1071 Checksums
  // =========================================================================
  logic        arp_pending;
  logic [47:0] arp_target_mac;
  logic [31:0] arp_target_ip;
  logic        synack_pending;
  logic        hb_pending;
  logic        ack_pending;

  logic        tx_active;
  tx_frame_t   tx_buf;
  logic [7:0]  tx_pkt_len;
  logic [3:0]  tx_beat_idx;
  logic [15:0] tx_tcp_seg_len;
  logic [31:0] tx_seq;
  logic [15:0] ip_id;

  logic        csum_s1_valid;
  logic        csum_s2_valid;
  logic [23:0] ip_sum_s1;
  logic [23:0] tcp_sum_a_s1;
  logic [23:0] tcp_sum_b_s1;

  logic [47:0] active_remote_mac;
  logic [31:0] active_remote_ip;
  logic [15:0] active_remote_port;

  always_comb begin
    if (tcp_peer_valid) begin
      active_remote_mac = tcp_peer_mac;
    end else if ((cfg_remote_mac_i != 48'd0) && (cfg_remote_mac_i != 48'hFFFF_FFFF_FFFF)) begin
      active_remote_mac = cfg_remote_mac_i;
    end else if (arp_peer_valid) begin
      active_remote_mac = arp_peer_mac;
    end else begin
      active_remote_mac = cfg_remote_mac_i;
    end

    if (tcp_peer_valid) begin
      active_remote_ip = tcp_peer_ip;
    end else if (cfg_remote_ip_i != 32'd0) begin
      active_remote_ip = cfg_remote_ip_i;
    end else if (arp_peer_valid) begin
      active_remote_ip = arp_peer_ip;
    end else begin
      active_remote_ip = cfg_remote_ip_i;
    end

    active_remote_port = tcp_peer_valid ? tcp_peer_port : cfg_remote_port_i;
  end

  assign ouch_tx_ready_o = !tx_active && !arp_pending && !synack_pending;

  logic [23:0] ip_sum_comb;
  logic [23:0] tcp_sum_a_comb;
  logic [23:0] tcp_sum_b_comb;
  logic [15:0] ip_csum_s2_comb;
  logic [15:0] tcp_csum_s2_comb;
  logic [15:0] ouch_pay_len_comb;
  tx_frame_t   ouch_hdr_comb;
  tx_frame_t   hb_frame_comb;

  always_comb begin
    ip_sum_comb = 24'd0;
    for (int w = 0; w < 10; w++) begin
      ip_sum_comb = ip_sum_comb + {8'd0, tx_buf[14 + 2 * w], tx_buf[15 + 2 * w]};
    end

    // Pseudo-header (src_ip, dst_ip, 0x0006, tcp_seg_len) + tx_buf[34..69]
    tcp_sum_a_comb = {8'd0, tx_buf[26], tx_buf[27]} +
                     {8'd0, tx_buf[28], tx_buf[29]} +
                     {8'd0, tx_buf[30], tx_buf[31]} +
                     {8'd0, tx_buf[32], tx_buf[33]} +
                     24'h00_0006 +
                     {8'd0, tx_tcp_seg_len};
    for (int w = 0; w < 18; w++) begin
      tcp_sum_a_comb = tcp_sum_a_comb + {8'd0, tx_buf[34 + 2 * w], tx_buf[35 + 2 * w]};
    end

    tcp_sum_b_comb = 24'd0;
    for (int w = 0; w < 18; w++) begin
      tcp_sum_b_comb = tcp_sum_b_comb + {8'd0, tx_buf[70 + 2 * w], tx_buf[71 + 2 * w]};
    end

    ip_csum_s2_comb  = fold_ones_comp16(ip_sum_s1);
    tcp_csum_s2_comb = fold_ones_comp16(tcp_sum_a_s1 + tcp_sum_b_s1);

    case (ouch_tx_i.cmd)
      OUCH_CMD_ENTER_LIMIT,
      OUCH_CMD_ENTER_IOC:   ouch_pay_len_comb = 16'd52;
      OUCH_CMD_CANCEL:      ouch_pay_len_comb = 16'd22;
      OUCH_CMD_REPLACE_IOC: ouch_pay_len_comb = 16'd50;
      default:              ouch_pay_len_comb = 16'd0;
    endcase

    ouch_hdr_comb = build_tcp_ip_hdr(
                      cfg_local_mac_i, active_remote_mac,
                      cfg_local_ip_i, active_remote_ip,
                      cfg_local_port_i, active_remote_port,
                      ip_id, ouch_pay_len_comb, tx_seq, rx_nxt,
                      TCP_FLAG_PSH | TCP_FLAG_ACK
                    );

    hb_frame_comb = build_tcp_ip_hdr(
                      cfg_local_mac_i, active_remote_mac,
                      cfg_local_ip_i, active_remote_ip,
                      cfg_local_port_i, active_remote_port,
                      ip_id, 16'd3, tx_seq, rx_nxt,
                      TCP_FLAG_PSH | TCP_FLAG_ACK
                    );
    hb_frame_comb[54] = 8'h00;
    hb_frame_comb[55] = 8'h01;
    hb_frame_comb[56] = "R";
  end

  logic [7:0] tx_rem_bytes;
  assign tx_rem_bytes     = tx_pkt_len - {1'b0, tx_beat_idx, 3'b000};
  assign m_axis_tx_tvalid = tx_active;
  assign m_axis_tx_tdata  = tx_buf[{tx_beat_idx, 3'b000} +: 8];
  assign m_axis_tx_tkeep  = tx_active ? keep_from_rem(tx_rem_bytes) : 8'h00;
  assign m_axis_tx_tlast  = tx_active && (tx_rem_bytes <= 8'd8);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      arp_pending    <= 1'b0;
      arp_target_mac <= 48'd0;
      arp_target_ip  <= 32'd0;
      synack_pending <= 1'b0;
      hb_pending     <= 1'b0;
      ack_pending    <= 1'b0;
      tx_active      <= 1'b0;
      tx_buf         <= '0;
      tx_pkt_len     <= 8'd0;
      tx_beat_idx    <= 4'd0;
      tx_tcp_seg_len <= 16'd0;
      tx_seq         <= 32'h0100_0000;
      ip_id          <= 16'd1;
      csum_s1_valid  <= 1'b0;
      csum_s2_valid  <= 1'b0;
      ip_sum_s1      <= 24'd0;
      tcp_sum_a_s1   <= 24'd0;
      tcp_sum_b_s1   <= 24'd0;
    end else begin
      // 2-cycle pipelined RFC 1071 checksum writeback (settles before Beat 3 & Beat 6)
      csum_s1_valid <= 1'b0;
      csum_s2_valid <= 1'b0;
      if (csum_s1_valid) begin
        ip_sum_s1     <= ip_sum_comb;
        tcp_sum_a_s1  <= tcp_sum_a_comb;
        tcp_sum_b_s1  <= tcp_sum_b_comb;
        csum_s2_valid <= 1'b1;
      end
      if (csum_s2_valid) begin
        tx_buf[24] <= ip_csum_s2_comb[15:8];
        tx_buf[25] <= ip_csum_s2_comb[7:0];
        tx_buf[50] <= tcp_csum_s2_comb[15:8];
        tx_buf[51] <= tcp_csum_s2_comb[7:0];
      end

      if (tx_active) begin
        if (m_axis_tx_tready) begin
          if (m_axis_tx_tlast) begin
            tx_active   <= 1'b0;
            tx_beat_idx <= 4'd0;
          end else begin
            tx_beat_idx <= tx_beat_idx + 4'd1;
          end
        end
      end else begin
        if (arp_pending) begin
          arp_pending <= 1'b0;
          tx_buf      <= build_arp_reply(cfg_local_mac_i, cfg_local_ip_i, arp_target_mac, arp_target_ip);
          tx_pkt_len  <= 8'd42;
          tx_beat_idx <= 4'd0;
          tx_active   <= 1'b1;
        end else if (synack_pending) begin
          synack_pending <= 1'b0;
          ack_pending    <= 1'b0;
          tx_buf         <= build_tcp_ip_hdr(
                              cfg_local_mac_i, active_remote_mac,
                              cfg_local_ip_i, active_remote_ip,
                              cfg_local_port_i, active_remote_port,
                              ip_id, 16'd0, tx_seq, rx_nxt,
                              TCP_FLAG_SYN | TCP_FLAG_ACK
                            );
          tx_pkt_len     <= 8'd54;
          tx_tcp_seg_len <= 16'd20;
          tx_beat_idx    <= 4'd0;
          tx_active      <= 1'b1;
          csum_s1_valid  <= 1'b1;
          tx_seq         <= tx_seq + 32'd1;
          ip_id          <= ip_id + 16'd1;
        end else if (ouch_tx_i.valid && (ouch_tx_i.cmd != OUCH_CMD_NONE)) begin
          case (ouch_tx_i.cmd)
            OUCH_CMD_ENTER_LIMIT,
            OUCH_CMD_ENTER_IOC: begin
              tx_buf <= populate_ouch_enter(
                          ouch_hdr_comb,
                          (ouch_tx_i.cmd == OUCH_CMD_ENTER_IOC),
                          ouch_tx_i.side,
                          ouch_tx_i.shares,
                          ouch_tx_i.price,
                          ouch_tx_i.new_token,
                          cfg_stock_symbol_i
                        );
            end
            OUCH_CMD_CANCEL: begin
              tx_buf <= populate_ouch_cancel(ouch_hdr_comb, ouch_tx_i.orig_token);
            end
            OUCH_CMD_REPLACE_IOC: begin
              tx_buf <= populate_ouch_replace(
                          ouch_hdr_comb,
                          ouch_tx_i.orig_token,
                          ouch_tx_i.new_token,
                          ouch_tx_i.shares,
                          ouch_tx_i.price
                        );
            end
            default: tx_buf <= ouch_hdr_comb;
          endcase
          ack_pending    <= 1'b0;
          tx_pkt_len     <= 8'd54 + ouch_pay_len_comb[7:0];
          tx_tcp_seg_len <= 16'd20 + ouch_pay_len_comb;
          tx_beat_idx    <= 4'd0;
          tx_active      <= 1'b1;
          csum_s1_valid  <= 1'b1;
          tx_seq         <= tx_seq + {16'd0, ouch_pay_len_comb};
          ip_id          <= ip_id + 16'd1;
        end else if (hb_pending) begin
          hb_pending     <= 1'b0;
          ack_pending    <= 1'b0;
          tx_buf         <= hb_frame_comb;
          tx_pkt_len     <= 8'd57;
          tx_tcp_seg_len <= 16'd23;
          tx_beat_idx    <= 4'd0;
          tx_active      <= 1'b1;
          csum_s1_valid  <= 1'b1;
          tx_seq         <= tx_seq + 32'd3;
          ip_id          <= ip_id + 16'd1;
        end else if (ack_pending) begin
          ack_pending    <= 1'b0;
          tx_buf         <= build_tcp_ip_hdr(
                              cfg_local_mac_i, active_remote_mac,
                              cfg_local_ip_i, active_remote_ip,
                              cfg_local_port_i, active_remote_port,
                              ip_id, 16'd0, tx_seq, rx_nxt,
                              TCP_FLAG_ACK
                            );
          tx_pkt_len     <= 8'd54;
          tx_tcp_seg_len <= 16'd20;
          tx_beat_idx    <= 4'd0;
          tx_active      <= 1'b1;
          csum_s1_valid  <= 1'b1;
          ip_id          <= ip_id + 16'd1;
        end
      end

      // New RX triggers take precedence over same-cycle arbiter clears
      if (arp_rx_pulse) begin
        arp_pending    <= 1'b1;
        arp_target_mac <= arp_rx_mac;
        arp_target_ip  <= arp_rx_ip;
      end
      if (tcp_syn_pulse) begin
        synack_pending <= 1'b1;
      end
      if (soup_hb_pulse) begin
        hb_pending <= 1'b1;
      end
      if (tcp_ack_req_s2) begin
        ack_pending <= 1'b1;
      end
    end
  end

endmodule
