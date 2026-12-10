`timescale 1ns / 1ps
/*
 * sfp2_rx: decodes the host's frames on SFP 2 (after eth_rx_mac): OUCH 5.0 replies and
 * control commands. Protocol: docs/protocol.md.
 *
 *   UDP dst port OUCH_PORT (4000): one OUCH 5.0 message per datagram
 *     'A' Accepted (64 B) -> OUCH_ACCEPTED  token = UserRefNum, order_ref = Order Ref Number,
 *                                           shares = Quantity, price = low 32 bits of Price
 *     'E' Executed (36 B) -> OUCH_EXECUTED  token, shares = Quantity, price = low 32 bits
 *     'C' Canceled (20 B) -> OUCH_CANCELED  token, shares = Quantity
 *   UDP dst port CTRL_PORT (4003): 'C', version 1, command, argument
 *     1 HELLO  learn the host's MAC and IP (every valid control frame also does this)
 *     2 RESET  one-cycle ctrl_rst_req (main.sv stretches it into the user reset)
 *     3 TRADE  ctrl_trade_enable <= argument bit 0
 *
 * Only IPv4 with a 20-byte header, protocol UDP, addressed to FPGA_IP, is accepted. Anything
 * else (ARP, IPv6, other ports, short or bad frames) is dropped and counted in rx_dropped;
 * a frame the MAC flags as bad (its fault_req pulse) is counted in rx_bad. Neither raises a
 * fault: a lost OUCH reply is caught by decision's ack timeout instead.
 *
 * The first RX_WORDS words of a frame are kept; every field used lies inside them. The frame
 * is decoded the cycle after its tlast and the result is registered one more cycle, so evt
 * pulses two cycles after tlast.
 *
 * The learned host address and ctrl_trade_enable are reset only by rst_link (power-up), not
 * by the user reset, so a RESET command does not forget the host.
 */
module sfp2_rx
  import tracker_pkg::*;
#(
  parameter logic [31:0] FPGA_IP   = 32'hC0A8_0A02,   // 192.168.10.2
  parameter logic [15:0] OUCH_PORT = 16'd4000,
  parameter logic [15:0] CTRL_PORT = 16'd4003
) (
  input  logic        clk,
  input  logic        rst_link,
  // frames from eth_rx_mac (no back-pressure)
  input  logic [63:0] s_tdata,
  input  logic [7:0]  s_tkeep,
  input  logic        s_tlast,
  input  logic        s_tvalid,
  input  logic        mac_bad,           // eth_rx_mac fault_req pulse
  // OUCH events to tracker_core
  output ouch_evt_t   evt,
  output logic        evt_valid,
  // control
  output logic        host_valid,        // a control frame has been seen
  output logic [47:0] host_mac,
  output logic [31:0] host_ip,
  output logic        ctrl_rst_req,      // one-cycle pulse
  output logic        ctrl_trade_enable,
  // counters (telemetry)
  output logic [15:0] rx_ouch,
  output logic [15:0] rx_dropped,
  output logic [15:0] rx_bad
);

  localparam int RX_WORDS = 11;          // 88 bytes: covers Accepted's Order Ref (frame 78..85)
  localparam int RX_BYTES = 8 * RX_WORDS;

  // Byte offsets inside the Ethernet frame.
  localparam int OFF_ETYPE   = 12;
  localparam int OFF_VERIHL  = 14;
  localparam int OFF_PROTO   = 23;
  localparam int OFF_SRC_IP  = 26;
  localparam int OFF_DST_IP  = 30;
  localparam int OFF_DPORT   = 36;
  localparam int OFF_PAYLOAD = 42;

  // ===========================================================================
  // Capture the first RX_WORDS words of each frame
  // ===========================================================================
  logic [RX_BYTES*8-1:0] buf_q;          // byte b at buf_q[8*b +: 8]
  logic [3:0]            word_idx;       // next word slot (saturates at RX_WORDS)
  logic [7:0]            nbytes;         // bytes received, saturating at 255
  logic                  done;           // a whole frame is in buf_q (one cycle)

  /* Count each beat's bytes (tkeep is contiguous from bit 0). */
  function automatic logic [3:0] keep_bytes(input logic [7:0] k);
    logic [3:0] n;
    n = 4'd0;
    for (int i = 0; i < 8; i++) n = n + {3'd0, k[i]};
    return n;
  endfunction

  /* Store each beat into its word slot and flag the frame end. */
  always_ff @(posedge clk) begin
    if (rst_link) begin
      buf_q    <= '0;
      word_idx <= '0;
      nbytes   <= '0;
      done     <= 1'b0;
    end else begin
      done <= 1'b0;
      if (s_tvalid) begin
        if (word_idx < 4'(RX_WORDS)) begin
          buf_q[64*word_idx +: 64] <= s_tdata;
          word_idx <= word_idx + 4'd1;
        end
        nbytes <= (nbytes > 8'd247) ? 8'd255 : nbytes + {4'd0, keep_bytes(s_tkeep)};
        if (s_tlast) begin
          done     <= 1'b1;
          word_idx <= '0;
        end
      end
      if (done) nbytes <= (s_tvalid ? {4'd0, keep_bytes(s_tkeep)} : 8'd0);
    end
  end

  /* Big-endian field readers over the capture buffer. */
  function automatic logic [7:0] b8(input int off);
    return buf_q[8*off +: 8];
  endfunction
  function automatic logic [15:0] b16(input int off);
    return {buf_q[8*off +: 8], buf_q[8*(off+1) +: 8]};
  endfunction
  function automatic logic [31:0] b32(input int off);
    return {b16(off), b16(off + 2)};
  endfunction
  function automatic logic [47:0] b48(input int off);
    return {b16(off), b32(off + 2)};
  endfunction
  function automatic logic [63:0] b64(input int off);
    return {b32(off), b32(off + 4)};
  endfunction

  // ===========================================================================
  // Decode (registered compares, then act)
  // ===========================================================================
  logic        dec_valid;
  logic        dec_ipv4_ok;      // IPv4, 20-byte header, UDP, to FPGA_IP
  logic        dec_is_ouch, dec_is_ctrl;
  logic [7:0]  dec_type, dec_cmd, dec_ver;
  logic        dec_arg0;         // bit 0 of the control argument
  logic [7:0]  dec_len;          // frame bytes (saturating)
  logic [47:0] dec_src_mac;
  logic [31:0] dec_src_ip;
  logic [31:0] dec_token, dec_qty_ae, dec_qty_c, dec_price_a, dec_price_e;
  logic [63:0] dec_ref;
  logic [31:0] unused_hi_a, unused_hi_e;

  /* Register the header checks and the candidate fields of the finished frame. */
  always_ff @(posedge clk) begin
    if (rst_link) begin
      dec_valid <= 1'b0;
    end else begin
      dec_valid <= done;
    end
    dec_ipv4_ok <= (b16(OFF_ETYPE) == 16'h0800) && (b8(OFF_VERIHL) == 8'h45) &&
                   (b8(OFF_PROTO) == 8'd17) && (b32(OFF_DST_IP) == FPGA_IP);
    dec_is_ouch <= (b16(OFF_DPORT) == OUCH_PORT);
    dec_is_ctrl <= (b16(OFF_DPORT) == CTRL_PORT);
    dec_len     <= nbytes;
    dec_type    <= b8(OFF_PAYLOAD);
    dec_ver     <= b8(OFF_PAYLOAD + 1);
    dec_cmd     <= b8(OFF_PAYLOAD + 2);
    dec_arg0    <= buf_q[8*(OFF_PAYLOAD + 3)];
    dec_src_mac <= b48(6);
    dec_src_ip  <= b32(OFF_SRC_IP);
    // OUCH 5.0 replies: Type 0, Timestamp 1..8, UserRefNum 9..12, then per type.
    dec_token   <= b32(OFF_PAYLOAD + 9);
    dec_qty_ae  <= b32(OFF_PAYLOAD + 14);                         // Accepted Quantity
    dec_qty_c   <= b32(OFF_PAYLOAD + 13);                         // Executed/Canceled Quantity
    {unused_hi_a, dec_price_a} <= b64(OFF_PAYLOAD + 26);          // Accepted Price
    {unused_hi_e, dec_price_e} <= b64(OFF_PAYLOAD + 17);          // Executed Price
    dec_ref     <= b64(OFF_PAYLOAD + 36);                         // Accepted Order Ref
  end

  // Minimum frame lengths (Ethernet header + IPv4 + UDP + message).
  localparam logic [7:0] LEN_A    = 8'(OFF_PAYLOAD + 64);
  localparam logic [7:0] LEN_E    = 8'(OFF_PAYLOAD + 36);
  localparam logic [7:0] LEN_C    = 8'(OFF_PAYLOAD + 20);
  localparam logic [7:0] LEN_CTRL = 8'(OFF_PAYLOAD + 4);

  logic ouch_a, ouch_e, ouch_c, ctrl_ok, take;

  assign ouch_a  = dec_ipv4_ok && dec_is_ouch && dec_type == "A" && dec_len >= LEN_A;
  assign ouch_e  = dec_ipv4_ok && dec_is_ouch && dec_type == "E" && dec_len >= LEN_E;
  assign ouch_c  = dec_ipv4_ok && dec_is_ouch && dec_type == "C" && dec_len >= LEN_C;
  assign ctrl_ok = dec_ipv4_ok && dec_is_ctrl && dec_type == "C" && dec_ver == 8'd1 &&
                   dec_len >= LEN_CTRL;
  assign take    = ouch_a || ouch_e || ouch_c || ctrl_ok;

  /* Turn a decoded frame into an OUCH event, a control action, or a drop count. */
  always_ff @(posedge clk) begin
    if (rst_link) begin
      evt               <= '0;
      evt_valid         <= 1'b0;
      host_valid        <= 1'b0;
      host_mac          <= '0;
      host_ip           <= '0;
      ctrl_rst_req      <= 1'b0;
      ctrl_trade_enable <= 1'b0;
      rx_ouch           <= '0;
      rx_dropped        <= '0;
      rx_bad            <= '0;
    end else begin
      evt_valid    <= 1'b0;
      ctrl_rst_req <= 1'b0;
      if (mac_bad) rx_bad <= rx_bad + 16'd1;
      if (dec_valid) begin
        if (!take) rx_dropped <= rx_dropped + 16'd1;
        if (ouch_a || ouch_e || ouch_c) begin
          rx_ouch   <= rx_ouch + 16'd1;
          evt_valid <= 1'b1;
          evt.token <= dec_token;
          if (ouch_a) begin
            evt.kind      <= OUCH_ACCEPTED;
            evt.shares    <= dec_qty_ae;
            evt.price     <= dec_price_a;
            evt.order_ref <= dec_ref;
          end else if (ouch_e) begin
            evt.kind      <= OUCH_EXECUTED;
            evt.shares    <= dec_qty_c;
            evt.price     <= dec_price_e;
            evt.order_ref <= '0;
          end else begin
            evt.kind      <= OUCH_CANCELED;
            evt.shares    <= dec_qty_c;
            evt.price     <= '0;
            evt.order_ref <= '0;
          end
        end
        if (ctrl_ok) begin
          host_valid <= 1'b1;
          host_mac   <= dec_src_mac;
          host_ip    <= dec_src_ip;
          if (dec_cmd == 8'd2) ctrl_rst_req <= 1'b1;
          if (dec_cmd == 8'd3) ctrl_trade_enable <= dec_arg0;
        end
      end
    end
  end

  // Upper price bytes are always zero for valid prices (max 0x7FFFFFFF).
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_ok;
  assign unused_ok = ^{unused_hi_a, unused_hi_e};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule
