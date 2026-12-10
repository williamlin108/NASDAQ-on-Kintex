`timescale 1ns / 1ps
/*
 * Cut-through 10GbE Ethernet / IPv4 / UDP / MoldUDP64 / NASDAQ TotalView-ITCH 5.0
 * streaming hardware parser for the 64-bit AXI-Stream datapath (156.25 MHz).
 */

module moldudp_itch_parser
  import hft_pkg::*;
(
  input  logic         clk,
  input  logic         rst_n,
  input  logic [15:0]  cfg_stock_locate_i,
  input  logic [63:0]  cfg_target_ticker_i,
  input  logic [31:0]  cfg_base_price_i,
  input  logic [15:0]  cfg_itch_udp_port_i,
  input  logic [63:0]  s_axis_tdata,
  input  logic [7:0]   s_axis_tkeep,
  input  logic         s_axis_tvalid,
  input  logic         s_axis_tlast,
  output logic         s_axis_tready,
  output itch_event_t  itch_evt_o,
  output logic [15:0]  active_locate_o,
  output logic         trading_halted_o,
  output logic         seq_gap_detected_o,
  output logic [31:0]  rx_msg_count_o
);

  localparam int unsigned ACC_SIZE      = 40;
  localparam int unsigned MSG_CAP_BYTES = 36; // Highest inspected ITCH offset is 35 (Price)

  typedef enum logic [2:0] {
    ST_ETH       = 3'd0,
    ST_IPV4      = 3'd1,
    ST_IPV4_OPT  = 3'd2,
    ST_UDP       = 3'd3,
    ST_MOLD_HDR  = 3'd4,
    ST_MSG_START = 3'd5,
    ST_MSG_BODY  = 3'd6,
    ST_DROP_PKT  = 3'd7
  } parse_state_e;

  /* Assemble a big-endian 16-bit integer from two consecutive wire bytes. */
  function automatic logic [15:0] be16(input logic [7:0] b0, input logic [7:0] b1);
    return {b0, b1};
  endfunction

  /* Assemble a big-endian 32-bit integer from four consecutive wire bytes. */
  function automatic logic [31:0] be32(
    input logic [7:0] b0, input logic [7:0] b1,
    input logic [7:0] b2, input logic [7:0] b3
  );
    return {b0, b1, b2, b3};
  endfunction

  /* Assemble a big-endian 48-bit timestamp from six consecutive wire bytes. */
  function automatic logic [47:0] be48(
    input logic [7:0] b0, input logic [7:0] b1, input logic [7:0] b2,
    input logic [7:0] b3, input logic [7:0] b4, input logic [7:0] b5
  );
    return {b0, b1, b2, b3, b4, b5};
  endfunction

  /* Assemble a big-endian 64-bit integer from eight consecutive wire bytes. */
  function automatic logic [63:0] be64(
    input logic [7:0] b0, input logic [7:0] b1, input logic [7:0] b2, input logic [7:0] b3,
    input logic [7:0] b4, input logic [7:0] b5, input logic [7:0] b6, input logic [7:0] b7
  );
    return {b0, b1, b2, b3, b4, b5, b6, b7};
  endfunction

  /* Map ITCH ASCII side indicator ('S' vs 'B') to internal side_e enum. */
  function automatic side_e decode_side(input logic [7:0] ascii_side);
    return (ascii_side == "S") ? SIDE_ASK : SIDE_BID;
  endfunction

  /* Validate the 20-byte base IPv4 header for unfragmented UDP payload. */
  function automatic logic ipv4_hdr_valid(
    input logic [7:0] ver_ihl,
    input logic [7:0] len_hi,
    input logic [7:0] len_lo,
    input logic [7:0] frag_hi,
    input logic [7:0] frag_lo,
    input logic [7:0] proto
  );
    logic [3:0]  ver;
    logic [3:0]  ihl;
    logic [5:0]  hdr_bytes;
    logic [15:0] tot_len;
    logic [15:0] frag;
    ver       = ver_ihl[7:4];
    ihl       = ver_ihl[3:0];
    hdr_bytes = {ihl, 2'b00};
    tot_len   = be16(len_hi, len_lo);
    frag      = be16(frag_hi, frag_lo) & 16'h3FFF;
    return (ver == 4'd4) && (ihl >= 4'd5) && (frag == 16'd0) && (proto == 8'h11) &&
           ((tot_len == 16'd0) || (tot_len >= ({10'd0, hdr_bytes} + 16'd28)));
  endfunction

  /* Clamp available byte count to at most max_val. */
  function automatic logic [5:0] clamp6(input logic [5:0] val, input logic [5:0] max_val);
    return (val > max_val) ? max_val : val;
  endfunction

  // ---------------------------------------------------------------------------
  // Stage 1: AXI-Stream byte compactor & 40-byte streaming barrel-shifter
  // ---------------------------------------------------------------------------
  parse_state_e        state_q, next_state;
  logic [7:0]          acc_q      [0:ACC_SIZE-1];
  logic [7:0]          next_acc   [0:ACC_SIZE-1];
  logic [5:0]          acc_cnt_q, next_acc_cnt;
  logic                pkt_eof_q;

  logic [5:0]          opt_rem_q, opt_rem_d;
  logic                udp_rem_en_q, udp_rem_en_d;
  logic [15:0]         udp_rem_q, udp_rem_d;
  logic [15:0]         msgs_rem_q, msgs_rem_d;

  logic [7:0]          msg_buf_q  [0:MSG_CAP_BYTES-1];
  logic [7:0]          msg_buf_d  [0:MSG_CAP_BYTES-1];
  logic [15:0]         msg_idx_q, msg_idx_d;
  logic [15:0]         msg_rem_q, msg_rem_d;
  logic [15:0]         msg_len_q, msg_len_d;

  logic                has_seen_pkt_q, has_seen_pkt_d;
  logic [63:0]         expected_seq_q, expected_seq_d;
  logic                seq_gap_d;

  // Stage 1 -> Stage 2 registered ITCH message handoff
  logic                s2_valid_q, s2_valid_d;
  logic [15:0]         s2_len_q, s2_len_d;
  logic [7:0]          s2_buf_q   [0:MSG_CAP_BYTES-1];
  logic [7:0]          s2_buf_d   [0:MSG_CAP_BYTES-1];

  // Stage 2 state for locate latching, halt flags, and 2-cycle 'U' Order Replace
  logic                locate_latched_q;
  logic [15:0]         latched_locate_q;
  logic                sys_halted_q;
  logic                stock_halted_q;

  logic                u_pending_q;
  logic [63:0]         u_new_ref_q;
  logic [31:0]         u_new_shares_q;
  logic [31:0]         u_new_price_q;
  logic [PRICE_BITS-1:0] u_px_idx_q;
  logic                u_px_in_range_q;
  logic [47:0]         u_ts_q;

  logic                s2_will_do_u_step2;
  logic                axis_fire;
  logic [7:0]          in_bytes   [0:7];
  logic [3:0]          in_cnt;
  logic                in_last;

  assign active_locate_o  = (locate_latched_q && (cfg_target_ticker_i != 64'd0))
                            ? latched_locate_q : cfg_stock_locate_i;
  assign trading_halted_o = sys_halted_q | stock_halted_q;

  // Keep tready high throughout every frame; pause only while draining post-tlast tail bytes.
  assign s_axis_tready = rst_n && !pkt_eof_q && (acc_cnt_q <= 6'd32);
  assign axis_fire     = s_axis_tvalid && s_axis_tready;

  always_comb begin
    for (int i = 0; i < 8; i++) begin
      in_bytes[i] = 8'h00;
    end
    in_cnt  = 4'd0;
    in_last = 1'b0;

    if (axis_fire) begin
      in_last = s_axis_tlast;
      for (int lane = 0; lane < 8; lane++) begin
        if (s_axis_tkeep[lane]) begin
          in_bytes[in_cnt[2:0]] = s_axis_tdata[8 * lane +: 8];
          in_cnt = in_cnt + 4'd1;
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Stage 1 combinational framing & variable-length message extraction
  // ---------------------------------------------------------------------------
  logic [5:0]  consume_cnt;
  logic [5:0]  rem_acc_cnt;
  logic [5:0]  eff_avail;
  logic        flush_pkt_now;
  logic        pkt_done_now;

  logic [5:0]  opt_eat_c;
  logic [15:0] udp_dst_port_c;
  logic [15:0] udp_len_c;
  logic [63:0] mold_seq_c;
  logic [15:0] mold_cnt_c;
  logic [63:0] next_seq_end_c;
  logic [15:0] cur_msg_len_c;
  logic [5:0]  body_eat_c;
  logic [7:0]  work_buf_c [0:MSG_CAP_BYTES-1];
  logic [5:0]  src_idx_c;
  logic [5:0]  in_off_c;

  always_comb begin
    next_state     = state_q;
    consume_cnt    = 6'd0;
    flush_pkt_now  = 1'b0;

    opt_rem_d      = opt_rem_q;
    udp_rem_en_d   = udp_rem_en_q;
    udp_rem_d      = udp_rem_q;
    msgs_rem_d     = msgs_rem_q;

    msg_buf_d      = msg_buf_q;
    msg_idx_d      = msg_idx_q;
    msg_rem_d      = msg_rem_q;
    msg_len_d      = msg_len_q;

    has_seen_pkt_d = has_seen_pkt_q;
    expected_seq_d = expected_seq_q;
    seq_gap_d      = seq_gap_detected_o;

    s2_valid_d     = 1'b0;
    s2_len_d       = s2_len_q;
    s2_buf_d       = s2_buf_q;

    opt_eat_c      = 6'd0;
    udp_dst_port_c = be16(acc_q[2], acc_q[3]);
    udp_len_c      = be16(acc_q[4], acc_q[5]);
    mold_seq_c     = be64(acc_q[10], acc_q[11], acc_q[12], acc_q[13],
                          acc_q[14], acc_q[15], acc_q[16], acc_q[17]);
    mold_cnt_c     = be16(acc_q[18], acc_q[19]);
    next_seq_end_c = mold_seq_c + {48'd0, mold_cnt_c};
    cur_msg_len_c  = be16(acc_q[0], acc_q[1]);
    body_eat_c     = 6'd0;
    for (int b = 0; b < MSG_CAP_BYTES; b++) begin
      work_buf_c[b] = 8'h00;
    end

    if (udp_rem_en_q && (udp_rem_q < {10'd0, acc_cnt_q})) begin
      eff_avail = udp_rem_q[5:0];
    end else begin
      eff_avail = acc_cnt_q;
    end

    case (state_q)
      ST_ETH: begin
        if (acc_cnt_q >= 6'd14) begin
          consume_cnt = 6'd14;
          next_state  = (be16(acc_q[12], acc_q[13]) == 16'h0800) ? ST_IPV4 : ST_DROP_PKT;
        end else if (pkt_eof_q) begin
          flush_pkt_now = 1'b1;
        end
      end

      ST_IPV4: begin
        if (acc_cnt_q >= 6'd20) begin
          consume_cnt = 6'd20;
          if (ipv4_hdr_valid(acc_q[0], acc_q[2], acc_q[3], acc_q[6], acc_q[7], acc_q[9])) begin
            if (acc_q[0][3:0] == 4'd5) begin
              next_state = ST_UDP;
            end else begin
              opt_rem_d  = {acc_q[0][3:0], 2'b00} - 6'd20;
              next_state = ST_IPV4_OPT;
            end
          end else begin
            next_state = ST_DROP_PKT;
          end
        end else if (pkt_eof_q) begin
          flush_pkt_now = 1'b1;
        end
      end

      ST_IPV4_OPT: begin
        if (acc_cnt_q == 6'd0) begin
          if (pkt_eof_q) begin
            flush_pkt_now = 1'b1;
          end
        end else begin
          opt_eat_c   = clamp6(clamp6(acc_cnt_q, 6'd16), opt_rem_q);
          consume_cnt = opt_eat_c;
          opt_rem_d   = opt_rem_q - opt_eat_c;
          if (opt_rem_q == opt_eat_c) begin
            next_state = ST_UDP;
          end
        end
      end

      ST_UDP: begin
        if (acc_cnt_q >= 6'd8) begin
          consume_cnt = 6'd8;
          if (((cfg_itch_udp_port_i == 16'd0) || (udp_dst_port_c == cfg_itch_udp_port_i)) &&
              ((udp_len_c == 16'd0) || (udp_len_c >= 16'd28))) begin
            udp_rem_en_d = (udp_len_c != 16'd0);
            udp_rem_d    = (udp_len_c != 16'd0) ? (udp_len_c - 16'd8) : 16'd0;
            next_state   = ST_MOLD_HDR;
          end else begin
            next_state = ST_DROP_PKT;
          end
        end else if (pkt_eof_q) begin
          flush_pkt_now = 1'b1;
        end
      end

      ST_MOLD_HDR: begin
        if (acc_cnt_q >= 6'd20) begin
          consume_cnt = 6'd20;
          if (udp_rem_en_q) begin
            udp_rem_d = udp_rem_q - 16'd20;
          end
          // Heartbeat (0x0000) and End-of-Session (0xFFFF) carry zero ITCH messages.
          if ((mold_cnt_c == 16'h0000) || (mold_cnt_c == 16'hFFFF)) begin
            next_state = ST_DROP_PKT;
          end else begin
            if (has_seen_pkt_q) begin
              if (mold_seq_c > expected_seq_q) begin
                seq_gap_d = 1'b1;
              end
              if (next_seq_end_c > expected_seq_q) begin
                expected_seq_d = next_seq_end_c;
              end
            end else begin
              has_seen_pkt_d = 1'b1;
              expected_seq_d = next_seq_end_c;
            end
            msgs_rem_d = mold_cnt_c;
            next_state = ST_MSG_START;
          end
        end else if (pkt_eof_q) begin
          flush_pkt_now = 1'b1;
        end
      end

      ST_MSG_START: begin
        if (msgs_rem_q == 16'd0) begin
          next_state = ST_DROP_PKT;
        end else if (!s2_will_do_u_step2) begin
          if (udp_rem_en_q && (udp_rem_q < 16'd2)) begin
            next_state = ST_DROP_PKT;
          end else if (eff_avail < 6'd2) begin
            if (pkt_eof_q) begin
              flush_pkt_now = 1'b1;
            end
          end else if (udp_rem_en_q && ({1'b0, udp_rem_q} < (17'd2 + {1'b0, cur_msg_len_c}))) begin
            next_state = ST_DROP_PKT;
          end else if (cur_msg_len_c == 16'd0) begin
            consume_cnt = 6'd2;
            if (udp_rem_en_q) begin
              udp_rem_d = udp_rem_q - 16'd2;
            end
            msgs_rem_d = msgs_rem_q - 16'd1;
            next_state = (msgs_rem_q == 16'd1) ? ST_DROP_PKT : ST_MSG_START;
          end else begin
            body_eat_c = clamp6(eff_avail - 6'd2, 6'd14);
            if ({10'd0, body_eat_c} > cur_msg_len_c) begin
              body_eat_c = cur_msg_len_c[5:0];
            end
            consume_cnt = 6'd2 + body_eat_c;
            if (udp_rem_en_q) begin
              udp_rem_d = udp_rem_q - {10'd0, consume_cnt};
            end

            for (int b = 0; b < MSG_CAP_BYTES; b++) begin
              if ((b < 14) && (6'(b) < body_eat_c)) begin
                work_buf_c[b] = acc_q[2 + b];
              end else begin
                work_buf_c[b] = 8'h00;
              end
            end

            if ({10'd0, body_eat_c} == cur_msg_len_c) begin
              s2_valid_d = 1'b1;
              s2_len_d   = cur_msg_len_c;
              s2_buf_d   = work_buf_c;
              msgs_rem_d = msgs_rem_q - 16'd1;
              next_state = (msgs_rem_q == 16'd1) ? ST_DROP_PKT : ST_MSG_START;
            end else begin
              msg_buf_d  = work_buf_c;
              msg_idx_d  = {10'd0, body_eat_c};
              msg_rem_d  = cur_msg_len_c - {10'd0, body_eat_c};
              msg_len_d  = cur_msg_len_c;
              next_state = ST_MSG_BODY;
            end
          end
        end
      end

      ST_MSG_BODY: begin
        if (!s2_will_do_u_step2) begin
          if (eff_avail == 6'd0) begin
            if (pkt_eof_q) begin
              flush_pkt_now = 1'b1;
            end else if (udp_rem_en_q && (udp_rem_q == 16'd0)) begin
              next_state = ST_DROP_PKT;
            end
          end else begin
            body_eat_c = clamp6(eff_avail, 6'd16);
            if ({10'd0, body_eat_c} > msg_rem_q) begin
              body_eat_c = msg_rem_q[5:0];
            end
            consume_cnt = body_eat_c;
            if (udp_rem_en_q) begin
              udp_rem_d = udp_rem_q - {10'd0, body_eat_c};
            end

            for (int b = 0; b < MSG_CAP_BYTES; b++) begin
              if ((16'(b) >= msg_idx_q) && (16'(b) < (msg_idx_q + {10'd0, body_eat_c}))) begin
                src_idx_c     = 6'(b) - msg_idx_q[5:0];
                work_buf_c[b] = acc_q[{2'b00, src_idx_c[3:0]}];
              end else begin
                work_buf_c[b] = msg_buf_q[b];
              end
            end

            if ({10'd0, body_eat_c} == msg_rem_q) begin
              s2_valid_d = 1'b1;
              s2_len_d   = msg_len_q;
              s2_buf_d   = work_buf_c;
              msgs_rem_d = msgs_rem_q - 16'd1;
              next_state = (msgs_rem_q == 16'd1) ? ST_DROP_PKT : ST_MSG_START;
            end else begin
              msg_buf_d  = work_buf_c;
              msg_idx_d  = msg_idx_q + {10'd0, body_eat_c};
              msg_rem_d  = msg_rem_q - {10'd0, body_eat_c};
              next_state = ST_MSG_BODY;
            end
          end
        end
      end

      ST_DROP_PKT: begin
        consume_cnt = acc_cnt_q;
      end
    endcase

    rem_acc_cnt  = acc_cnt_q - consume_cnt;
    next_acc_cnt = rem_acc_cnt + {2'b00, in_cnt};

    src_idx_c = 6'd0;
    in_off_c  = 6'd0;
    for (int i = 0; i < ACC_SIZE; i++) begin
      if (6'(i) < rem_acc_cnt) begin
        src_idx_c   = 6'(i) + consume_cnt;
        next_acc[i] = (src_idx_c < 6'(ACC_SIZE)) ? acc_q[src_idx_c] : 8'h00;
      end else begin
        in_off_c = 6'(i) - rem_acc_cnt;
        if (in_off_c < {2'b00, in_cnt}) begin
          next_acc[i] = in_bytes[in_off_c[2:0]];
        end else begin
          next_acc[i] = 8'h00;
        end
      end
    end

    pkt_done_now = flush_pkt_now ||
                   ((state_q == ST_DROP_PKT) && axis_fire && in_last) ||
                   ((next_state == ST_DROP_PKT) && (pkt_eof_q || (axis_fire && in_last)) &&
                    (next_acc_cnt == 6'd0));
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state_q            <= ST_ETH;
      acc_cnt_q          <= 6'd0;
      pkt_eof_q          <= 1'b0;
      opt_rem_q          <= 6'd0;
      udp_rem_en_q       <= 1'b0;
      udp_rem_q          <= 16'd0;
      msgs_rem_q         <= 16'd0;
      msg_idx_q          <= 16'd0;
      msg_rem_q          <= 16'd0;
      msg_len_q          <= 16'd0;
      has_seen_pkt_q     <= 1'b0;
      expected_seq_q     <= 64'd0;
      seq_gap_detected_o <= 1'b0;
      s2_valid_q         <= 1'b0;
      s2_len_q           <= 16'd0;
      for (int i = 0; i < ACC_SIZE; i++) begin
        acc_q[i] <= 8'h00;
      end
      for (int b = 0; b < MSG_CAP_BYTES; b++) begin
        msg_buf_q[b] <= 8'h00;
        s2_buf_q[b]  <= 8'h00;
      end
    end else begin
      opt_rem_q          <= opt_rem_d;
      udp_rem_en_q       <= udp_rem_en_d;
      udp_rem_q          <= udp_rem_d;
      msgs_rem_q         <= msgs_rem_d;
      msg_buf_q          <= msg_buf_d;
      msg_idx_q          <= msg_idx_d;
      msg_rem_q          <= msg_rem_d;
      msg_len_q          <= msg_len_d;
      has_seen_pkt_q     <= has_seen_pkt_d;
      expected_seq_q     <= expected_seq_d;
      seq_gap_detected_o <= seq_gap_d;
      s2_valid_q         <= s2_valid_d;
      s2_len_q           <= s2_len_d;
      s2_buf_q           <= s2_buf_d;

      if (pkt_done_now) begin
        state_q   <= ST_ETH;
        acc_cnt_q <= 6'd0;
        pkt_eof_q <= 1'b0;
        for (int i = 0; i < ACC_SIZE; i++) begin
          acc_q[i] <= 8'h00;
        end
      end else begin
        state_q   <= next_state;
        acc_cnt_q <= next_acc_cnt;
        acc_q     <= next_acc;
        if (axis_fire && in_last) begin
          pkt_eof_q <= 1'b1;
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Stage 2: ITCH 5.0 field decode, locate filter, and 2-cycle 'U' micro-ops
  // ---------------------------------------------------------------------------
  logic [7:0]          s2_type;
  logic [15:0]         s2_locate;
  logic [47:0]         s2_ts;
  logic [63:0]         s2_ref_11;
  logic [63:0]         s2_ref_19;
  logic [31:0]         s2_u32_19;
  logic [31:0]         s2_u32_20;
  logic [31:0]         s2_u32_27;
  logic [31:0]         s2_u32_31;
  logic [31:0]         s2_u32_32;
  logic [31:0]         px_conv_in;
  logic [PRICE_BITS:0] px_conv_out;
  logic                s2_loc_match;

  assign s2_type      = s2_buf_q[0];
  assign s2_locate    = be16(s2_buf_q[1], s2_buf_q[2]);
  assign s2_ts        = be48(s2_buf_q[5], s2_buf_q[6], s2_buf_q[7],
                             s2_buf_q[8], s2_buf_q[9], s2_buf_q[10]);
  assign s2_ref_11    = be64(s2_buf_q[11], s2_buf_q[12], s2_buf_q[13], s2_buf_q[14],
                             s2_buf_q[15], s2_buf_q[16], s2_buf_q[17], s2_buf_q[18]);
  assign s2_ref_19    = be64(s2_buf_q[19], s2_buf_q[20], s2_buf_q[21], s2_buf_q[22],
                             s2_buf_q[23], s2_buf_q[24], s2_buf_q[25], s2_buf_q[26]);
  assign s2_u32_19    = be32(s2_buf_q[19], s2_buf_q[20], s2_buf_q[21], s2_buf_q[22]);
  assign s2_u32_20    = be32(s2_buf_q[20], s2_buf_q[21], s2_buf_q[22], s2_buf_q[23]);
  assign s2_u32_27    = be32(s2_buf_q[27], s2_buf_q[28], s2_buf_q[29], s2_buf_q[30]);
  assign s2_u32_31    = be32(s2_buf_q[31], s2_buf_q[32], s2_buf_q[33], s2_buf_q[34]);
  assign s2_u32_32    = be32(s2_buf_q[32], s2_buf_q[33], s2_buf_q[34], s2_buf_q[35]);

  // Share one multiply-shift tick converter across A, F, C, P (offset 32..35) and U (31..34).
  assign px_conv_in   = (s2_type == "U") ? s2_u32_31 : s2_u32_32;
  assign px_conv_out  = price_to_idx_checked(px_conv_in, cfg_base_price_i);

  assign s2_loc_match = (s2_locate == active_locate_o);
  assign s2_will_do_u_step2 = s2_valid_q && (s2_type == "U") &&
                              (s2_len_q >= 16'd35) && s2_loc_match;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      itch_evt_o       <= '0;
      locate_latched_q <= 1'b0;
      latched_locate_q <= 16'd0;
      sys_halted_q     <= 1'b0;
      stock_halted_q   <= 1'b0;
      rx_msg_count_o   <= 32'd0;
      u_pending_q      <= 1'b0;
      u_new_ref_q      <= 64'd0;
      u_new_shares_q   <= 32'd0;
      u_new_price_q    <= 32'd0;
      u_px_idx_q       <= '0;
      u_px_in_range_q  <= 1'b0;
      u_ts_q           <= 48'd0;
    end else begin
      itch_evt_o <= '0;

      if (u_pending_q) begin
        itch_evt_o.valid          <= 1'b1;
        itch_evt_o.op             <= ITCH_OP_REPLACE_ADD;
        itch_evt_o.order_ref      <= u_new_ref_q;
        itch_evt_o.side           <= SIDE_BID;
        itch_evt_o.price          <= u_new_price_q;
        itch_evt_o.price_idx      <= u_px_idx_q;
        itch_evt_o.price_in_range <= u_px_in_range_q;
        itch_evt_o.shares         <= u_new_shares_q;
        itch_evt_o.printable      <= 1'b0;
        itch_evt_o.timestamp_ns   <= u_ts_q;
        u_pending_q               <= 1'b0;
      end else if (s2_valid_q) begin
        rx_msg_count_o <= rx_msg_count_o + 32'd1;

        unique case (s2_type)
          "R": begin
            if ((s2_len_q >= 16'd39) && (cfg_target_ticker_i != 64'd0) &&
                (s2_ref_11 == cfg_target_ticker_i)) begin
              locate_latched_q <= 1'b1;
              latched_locate_q <= s2_locate;
            end
          end

          "S": begin
            if (s2_len_q >= 16'd12) begin
              if ((s2_buf_q[11] == "M") || (s2_buf_q[11] == "E")) begin
                sys_halted_q <= 1'b1;
              end else if ((s2_buf_q[11] == "S") || (s2_buf_q[11] == "Q")) begin
                sys_halted_q <= 1'b0;
              end
            end
          end

          "H": begin
            if ((s2_len_q >= 16'd25) && s2_loc_match) begin
              if (s2_buf_q[19] == "T") begin
                stock_halted_q <= 1'b0;
              end else if ((s2_buf_q[19] == "H") || (s2_buf_q[19] == "P") ||
                           (s2_buf_q[19] == "Q")) begin
                stock_halted_q <= 1'b1;
              end
            end
          end

          "A", "F": begin
            if (((s2_type == "A") ? (s2_len_q >= 16'd36) : (s2_len_q >= 16'd40)) &&
                s2_loc_match) begin
              itch_evt_o.valid          <= 1'b1;
              itch_evt_o.op             <= ITCH_OP_ADD;
              itch_evt_o.order_ref      <= s2_ref_11;
              itch_evt_o.side           <= decode_side(s2_buf_q[19]);
              itch_evt_o.price          <= s2_u32_32;
              itch_evt_o.price_idx      <= px_conv_out[PRICE_BITS-1:0];
              itch_evt_o.price_in_range <= px_conv_out[PRICE_BITS];
              itch_evt_o.shares         <= s2_u32_20;
              itch_evt_o.printable      <= 1'b0;
              itch_evt_o.timestamp_ns   <= s2_ts;
            end
          end

          "E": begin
            if ((s2_len_q >= 16'd31) && s2_loc_match) begin
              itch_evt_o.valid        <= 1'b1;
              itch_evt_o.op           <= ITCH_OP_EXEC;
              itch_evt_o.order_ref    <= s2_ref_11;
              itch_evt_o.shares       <= s2_u32_19;
              itch_evt_o.printable    <= 1'b1;
              itch_evt_o.timestamp_ns <= s2_ts;
            end
          end

          "C": begin
            if ((s2_len_q >= 16'd36) && s2_loc_match) begin
              itch_evt_o.valid          <= 1'b1;
              itch_evt_o.op             <= ITCH_OP_EXEC;
              itch_evt_o.order_ref      <= s2_ref_11;
              itch_evt_o.price          <= s2_u32_32;
              itch_evt_o.price_idx      <= px_conv_out[PRICE_BITS-1:0];
              itch_evt_o.price_in_range <= px_conv_out[PRICE_BITS];
              itch_evt_o.shares         <= s2_u32_19;
              itch_evt_o.printable      <= (s2_buf_q[31] == "Y");
              itch_evt_o.timestamp_ns   <= s2_ts;
            end
          end

          "X": begin
            if ((s2_len_q >= 16'd23) && s2_loc_match) begin
              itch_evt_o.valid        <= 1'b1;
              itch_evt_o.op           <= ITCH_OP_CANCEL;
              itch_evt_o.order_ref    <= s2_ref_11;
              itch_evt_o.shares       <= s2_u32_19;
              itch_evt_o.printable    <= 1'b0;
              itch_evt_o.timestamp_ns <= s2_ts;
            end
          end

          "D": begin
            if ((s2_len_q >= 16'd19) && s2_loc_match) begin
              itch_evt_o.valid        <= 1'b1;
              itch_evt_o.op           <= ITCH_OP_DELETE;
              itch_evt_o.order_ref    <= s2_ref_11;
              itch_evt_o.printable    <= 1'b0;
              itch_evt_o.timestamp_ns <= s2_ts;
            end
          end

          "U": begin
            if ((s2_len_q >= 16'd35) && s2_loc_match) begin
              itch_evt_o.valid        <= 1'b1;
              itch_evt_o.op           <= ITCH_OP_REPLACE_DEL;
              itch_evt_o.order_ref    <= s2_ref_11;
              itch_evt_o.printable    <= 1'b0;
              itch_evt_o.timestamp_ns <= s2_ts;

              u_pending_q             <= 1'b1;
              u_new_ref_q             <= s2_ref_19;
              u_new_shares_q          <= s2_u32_27;
              u_new_price_q           <= s2_u32_31;
              u_px_idx_q              <= px_conv_out[PRICE_BITS-1:0];
              u_px_in_range_q         <= px_conv_out[PRICE_BITS];
              u_ts_q                  <= s2_ts;
            end
          end

          "P": begin
            if ((s2_len_q >= 16'd44) && s2_loc_match) begin
              itch_evt_o.valid          <= 1'b1;
              itch_evt_o.op             <= ITCH_OP_TRADE_P;
              itch_evt_o.order_ref      <= s2_ref_11;
              itch_evt_o.side           <= decode_side(s2_buf_q[19]);
              itch_evt_o.price          <= s2_u32_32;
              itch_evt_o.price_idx      <= px_conv_out[PRICE_BITS-1:0];
              itch_evt_o.price_in_range <= px_conv_out[PRICE_BITS];
              itch_evt_o.shares         <= s2_u32_20;
              itch_evt_o.printable      <= 1'b1;
              itch_evt_o.timestamp_ns   <= s2_ts;
            end
          end

          default: begin
            // Unhandled ITCH 5.0 message types are framed and skipped cleanly.
          end
        endcase
      end
    end
  end

endmodule
