`timescale 1ns / 1ps
/*
 * Self-checking Verilator unit testbench for ouch_io.sv.
 *
 * Verifies ARP responder, passive & direct-replay TCP state, exact RFC 1071 IPv4/TCP
 * checksums (== 0xFFFF) on all emitted frames (ARP, SYN-ACK, ACK, Heartbeat, Enter,
 * Cancel, Replace), AXI-Stream backpressure, and single/multi-packet OUCH 4.2 RX parsing.
 */

module tb_ouch_io;
  import hft_pkg::*;

  localparam logic [47:0] LOCAL_MAC   = 48'h02_00_00_00_00_02;
  localparam logic [47:0] REMOTE_MAC  = 48'h02_00_00_00_00_01;
  localparam logic [31:0] LOCAL_IP    = 32'h0A_00_00_02; // 10.0.0.2
  localparam logic [31:0] REMOTE_IP   = 32'h0A_00_00_01; // 10.0.0.1
  localparam logic [15:0] LOCAL_PORT  = 16'd15000;
  localparam logic [15:0] REMOTE_PORT = 16'd54321;
  localparam logic [63:0] STOCK_SYM   = "AAPL    ";

  logic         clk;
  logic         rst_n;
  ouch_tx_cmd_t ouch_tx_i;
  logic         ouch_tx_ready_o;
  ouch_rx_evt_t ouch_rx_o;
  logic         tcp_established_o;

  logic [63:0]  s_axis_rx_tdata;
  logic [7:0]   s_axis_rx_tkeep;
  logic         s_axis_rx_tvalid;
  logic         s_axis_rx_tlast;
  logic         s_axis_rx_tready;

  logic [63:0]  m_axis_tx_tdata;
  logic [7:0]   m_axis_tx_tkeep;
  logic         m_axis_tx_tvalid;
  logic         m_axis_tx_tlast;
  logic         m_axis_tx_tready;

  logic [7:0]   cap_pkt [0:255];
  int           cap_len;
  logic         backpressure_en;
  int           bp_lfsr;

  ouch_rx_evt_t rx_evt_q [$];
  int           tests_passed;

  ouch_io dut (
    .clk                (clk),
    .rst_n              (rst_n),
    .cfg_local_mac_i    (LOCAL_MAC),
    .cfg_remote_mac_i   (REMOTE_MAC),
    .cfg_local_ip_i     (LOCAL_IP),
    .cfg_remote_ip_i    (REMOTE_IP),
    .cfg_local_port_i   (LOCAL_PORT),
    .cfg_remote_port_i  (REMOTE_PORT),
    .cfg_stock_symbol_i (STOCK_SYM),
    .ouch_tx_i          (ouch_tx_i),
    .ouch_tx_ready_o    (ouch_tx_ready_o),
    .ouch_rx_o          (ouch_rx_o),
    .tcp_established_o  (tcp_established_o),
    .s_axis_rx_tdata    (s_axis_rx_tdata),
    .s_axis_rx_tkeep    (s_axis_rx_tkeep),
    .s_axis_rx_tvalid   (s_axis_rx_tvalid),
    .s_axis_rx_tlast    (s_axis_rx_tlast),
    .s_axis_rx_tready   (s_axis_rx_tready),
    .m_axis_tx_tdata    (m_axis_tx_tdata),
    .m_axis_tx_tkeep    (m_axis_tx_tkeep),
    .m_axis_tx_tvalid   (m_axis_tx_tvalid),
    .m_axis_tx_tlast    (m_axis_tx_tlast),
    .m_axis_tx_tready   (m_axis_tx_tready)
  );

  initial begin
    clk = 1'b0;
    forever #3.2 clk = ~clk; // 156.25 MHz
  end

  always @(posedge clk) begin
    if (!rst_n) begin
      rx_evt_q.delete();
      bp_lfsr          <= 32'hACE1;
      m_axis_tx_tready <= 1'b1;
    end else begin
      if (ouch_rx_o.valid) begin
        rx_evt_q.push_back(ouch_rx_o);
      end
      bp_lfsr <= {bp_lfsr[30:0], bp_lfsr[31] ^ bp_lfsr[21] ^ bp_lfsr[1] ^ bp_lfsr[0]};
      if (backpressure_en) begin
        m_axis_tx_tready <= bp_lfsr[0];
      end else begin
        m_axis_tx_tready <= 1'b1;
      end
    end
  end

  /* Fail immediately with a descriptive assertion message. */
  task automatic check_cond(input bit cond, input string msg);
    if (!cond) begin
      $display("FAIL: %s (time=%0t)", msg, $time);
      $fatal(1);
    end
  endtask

  /* Compute the un-negated 16-bit RFC 1071 1's-complement sum over an IPv4 header. */
  function automatic logic [15:0] calc_ipv4_ones_sum(input int ip_off, input int ip_bytes);
    int unsigned sum;
    sum = 0;
    for (int i = 0; i < ip_bytes; i += 2) begin
      sum += {16'd0, cap_pkt[ip_off + i], cap_pkt[ip_off + i + 1]};
    end
    while ((sum >> 16) != 0) begin
      sum = (sum & 32'hFFFF) + (sum >> 16);
    end
    return sum[15:0];
  endfunction

  /* Compute the un-negated 16-bit RFC 1071 1's-complement sum over TCP pseudo-header + segment. */
  function automatic logic [15:0] calc_tcp_ones_sum(input int ip_off, input int tcp_off, input int tcp_len);
    int unsigned sum;
    sum = 0;
    // IPv4 Pseudo-Header: src_ip, dst_ip, 0x0006, tcp_len
    sum += {16'd0, cap_pkt[ip_off + 12], cap_pkt[ip_off + 13]};
    sum += {16'd0, cap_pkt[ip_off + 14], cap_pkt[ip_off + 15]};
    sum += {16'd0, cap_pkt[ip_off + 16], cap_pkt[ip_off + 17]};
    sum += {16'd0, cap_pkt[ip_off + 18], cap_pkt[ip_off + 19]};
    sum += 32'h0006;
    sum += tcp_len;
    for (int i = 0; i < tcp_len; i += 2) begin
      logic [7:0] hi_b;
      logic [7:0] lo_b;
      hi_b = cap_pkt[tcp_off + i];
      lo_b = ((i + 1) < tcp_len) ? cap_pkt[tcp_off + i + 1] : 8'h00;
      sum += {16'd0, hi_b, lo_b};
    end
    while ((sum >> 16) != 0) begin
      sum = (sum & 32'hFFFF) + (sum >> 16);
    end
    return sum[15:0];
  endfunction

  /* Verify Ethernet/IPv4/TCP headers and exact 0xFFFF RFC 1071 IPv4 & TCP checksums on cap_pkt. */
  task automatic verify_tcp_ip_frame(
    input int          expected_len,
    input logic [7:0]  expected_flags,
    input string       label
  );
    logic [15:0] ip_sum;
    logic [15:0] tcp_sum;
    logic [15:0] ip_tot;
    ip_tot  = {cap_pkt[16], cap_pkt[17]};
    ip_sum  = calc_ipv4_ones_sum(14, 20);
    tcp_sum = calc_tcp_ones_sum(14, 34, int'(ip_tot) - 20);

    check_cond(cap_len == expected_len, {label, ": unexpected frame length"});
    check_cond({cap_pkt[12], cap_pkt[13]} == 16'h0800, {label, ": EtherType != 0x0800"});
    check_cond(int'(ip_tot) == (expected_len - 14), {label, ": IPv4 total_len mismatch"});
    check_cond(cap_pkt[23] == 8'h06, {label, ": IPv4 proto != TCP"});
    check_cond(ip_sum == 16'hFFFF, $sformatf("%s: IPv4 RFC1071 sum 0x%04x != 0xFFFF", label, ip_sum));
    check_cond(tcp_sum == 16'hFFFF, $sformatf("%s: TCP RFC1071 sum 0x%04x != 0xFFFF", label, tcp_sum));
    check_cond(cap_pkt[47] == expected_flags, {label, ": TCP flags mismatch"});
    check_cond({cap_pkt[34], cap_pkt[35]} == LOCAL_PORT, {label, ": TCP src port mismatch"});
    check_cond({cap_pkt[36], cap_pkt[37]} == REMOTE_PORT, {label, ": TCP dst port mismatch"});
  endtask

  /* Verify 14-byte OUCH order token ("T3HFT00000" + BE32 token) inside cap_pkt at offset base. */
  task automatic verify_tx_token(input int base, input logic [31:0] expected_tok, input string label);
    string prefix;
    logic [31:0] got_tok;
    prefix = "T3HFT00000";
    for (int i = 0; i < 10; i++) begin
      check_cond(cap_pkt[base + i] == prefix[i], {label, ": token prefix mismatch"});
    end
    got_tok = {cap_pkt[base + 10], cap_pkt[base + 11], cap_pkt[base + 12], cap_pkt[base + 13]};
    check_cond(got_tok == expected_tok, {label, ": token BE32 mismatch"});
  endtask

  /* Capture one complete AXI-Stream packet from m_axis_tx_* into cap_pkt[0..cap_len-1]. */
  task automatic capture_tx_packet(input int timeout_cyc, input string label);
    int cyc;
    bit done;
    cap_len = 0;
    for (int i = 0; i < 256; i++) begin
      cap_pkt[i] = 8'h00;
    end
    cyc  = 0;
    done = 1'b0;
    while (!done) begin
      @(posedge clk);
      cyc++;
      check_cond(cyc < timeout_cyc, {label, ": timeout waiting for m_axis_tx packet"});
      if (m_axis_tx_tvalid && m_axis_tx_tready) begin
        for (int b = 0; b < 8; b++) begin
          if (m_axis_tx_tkeep[b]) begin
            cap_pkt[cap_len] = m_axis_tx_tdata[b * 8 +: 8];
            cap_len++;
          end
        end
        if (m_axis_tx_tlast) begin
          done = 1'b1;
        end
      end
    end
  endtask

  /* Stream a raw byte buffer into s_axis_rx_* over 64-bit AXI-Stream beats. */
  task automatic send_rx_frame(input logic [7:0] pkt [], input int pkt_len);
    int idx;
    idx = 0;
    while (idx < pkt_len) begin
      logic [63:0] beat_data;
      logic [7:0]  beat_keep;
      int          rem;
      beat_data = 64'd0;
      beat_keep = 8'd0;
      rem       = pkt_len - idx;
      for (int b = 0; b < 8; b++) begin
        if (b < rem) begin
          beat_data[b * 8 +: 8] = pkt[idx + b];
          beat_keep[b]          = 1'b1;
        end
      end
      s_axis_rx_tdata  <= beat_data;
      s_axis_rx_tkeep  <= beat_keep;
      s_axis_rx_tvalid <= 1'b1;
      s_axis_rx_tlast  <= (rem <= 8);
      do begin
        @(posedge clk);
      end while (!s_axis_rx_tready);
      idx += 8;
    end
    s_axis_rx_tvalid <= 1'b0;
    s_axis_rx_tkeep  <= 8'h00;
    s_axis_rx_tlast  <= 1'b0;
    s_axis_rx_tdata  <= 64'd0;
  endtask

  /* Issue one outbound ouch_tx_i command using standard valid/ready handshaking. */
  task automatic issue_ouch_cmd(input ouch_tx_cmd_t cmd);
    ouch_tx_i <= cmd;
    do begin
      @(posedge clk);
    end while (!ouch_tx_ready_o);
    ouch_tx_i <= '0;
  endtask

  /* Build a host-to-FPGA Ethernet + IPv4 + TCP segment with optional TCP options and pad. */
  task automatic build_rx_tcp_pkt(
    output logic [7:0] pkt [],
    input  logic [31:0] seq_num,
    input  logic [31:0] ack_num,
    input  logic [7:0]  flags,
    input  int          opt_bytes,
    input  logic [7:0]  payload [],
    input  int          pay_len,
    input  int          eth_pad_bytes
  );
    int tcp_hdr_len;
    int ip_tot_len;
    int total_len;
    tcp_hdr_len = 20 + opt_bytes;
    ip_tot_len  = 20 + tcp_hdr_len + pay_len;
    total_len   = 14 + ip_tot_len + eth_pad_bytes;
    pkt = new[total_len];
    for (int i = 0; i < total_len; i++) begin
      pkt[i] = 8'h00;
    end
    for (int i = 0; i < 6; i++) begin
      pkt[i]     = LOCAL_MAC[(5 - i) * 8 +: 8];
      pkt[6 + i] = REMOTE_MAC[(5 - i) * 8 +: 8];
    end
    pkt[12] = 8'h08;
    pkt[13] = 8'h00;
    pkt[14] = 8'h45;
    pkt[16] = ip_tot_len[15:8];
    pkt[17] = ip_tot_len[7:0];
    pkt[22] = 8'd64;
    pkt[23] = 8'h06;
    for (int i = 0; i < 4; i++) begin
      pkt[26 + i] = REMOTE_IP[(3 - i) * 8 +: 8];
      pkt[30 + i] = LOCAL_IP[(3 - i) * 8 +: 8];
      pkt[38 + i] = seq_num[(3 - i) * 8 +: 8];
      pkt[42 + i] = ack_num[(3 - i) * 8 +: 8];
    end
    pkt[34] = REMOTE_PORT[15:8];
    pkt[35] = REMOTE_PORT[7:0];
    pkt[36] = LOCAL_PORT[15:8];
    pkt[37] = LOCAL_PORT[7:0];
    pkt[46] = {4'(tcp_hdr_len / 4), 4'd0};
    pkt[47] = flags;
    pkt[48] = 8'hFF;
    pkt[49] = 8'hFF;
    for (int i = 0; i < pay_len; i++) begin
      pkt[14 + 20 + tcp_hdr_len + i] = payload[i];
    end
  endtask

  /* Append a SoupBinTCP ('S') + OUCH 4.2 message with 14B token into a dynamic byte queue. */
  task automatic append_soup_ouch_msg(
    ref   logic [7:0]  stream [$],
    input logic [7:0]  msg_type,
    input int          ouch_len,
    input logic [31:0] tok,
    input logic [63:0] order_ref,
    input logic [31:0] shares,
    input logic [31:0] price
  );
    logic [7:0]  mbuf [];
    logic [15:0] soup_len;
    string       prefix;
    mbuf     = new[ouch_len];
    soup_len = 16'(ouch_len + 1);
    prefix   = "T3HFT00000";
    for (int i = 0; i < ouch_len; i++) begin
      mbuf[i] = 8'h00;
    end
    mbuf[0] = msg_type;
    for (int i = 0; i < 10; i++) begin
      mbuf[9 + i] = prefix[i];
    end
    for (int i = 0; i < 4; i++) begin
      mbuf[19 + i] = tok[(3 - i) * 8 +: 8];
      if ((23 + i) < ouch_len) begin
        mbuf[23 + i] = shares[(3 - i) * 8 +: 8];
      end
      if ((27 + i) < ouch_len) begin
        mbuf[27 + i] = price[(3 - i) * 8 +: 8];
      end
    end
    for (int i = 0; i < 8; i++) begin
      if ((49 + i) < ouch_len) begin
        mbuf[49 + i] = order_ref[(7 - i) * 8 +: 8];
      end
    end
    stream.push_back(soup_len[15:8]);
    stream.push_back(soup_len[7:0]);
    stream.push_back("S");
    for (int i = 0; i < ouch_len; i++) begin
      stream.push_back(mbuf[i]);
    end
  endtask

  /* Test 1: ARP Request filtering and padded/unpadded ARP Reply generation. */
  task automatic test_arp_responder();
    logic [7:0]  arp_pkt [];
    logic [47:0] sender_mac;
    logic [31:0] sender_ip;
    sender_mac = 48'hDE_AD_BE_EF_12_34;
    sender_ip  = 32'h0A_00_00_55;

    // 1a. Non-matching target IP (10.0.0.99) must be ignored
    arp_pkt = new[42];
    for (int i = 0; i < 42; i++) arp_pkt[i] = 8'h00;
    for (int i = 0; i < 6; i++) begin
      arp_pkt[i]      = 8'hFF;
      arp_pkt[6 + i]  = sender_mac[(5 - i) * 8 +: 8];
      arp_pkt[22 + i] = sender_mac[(5 - i) * 8 +: 8];
    end
    arp_pkt[12] = 8'h08; arp_pkt[13] = 8'h06;
    arp_pkt[15] = 8'h01; arp_pkt[16] = 8'h08; arp_pkt[17] = 8'h00;
    arp_pkt[18] = 8'h06; arp_pkt[19] = 8'h04; arp_pkt[21] = 8'h01;
    for (int i = 0; i < 4; i++) arp_pkt[28 + i] = sender_ip[(3 - i) * 8 +: 8];
    arp_pkt[38] = 8'h0A; arp_pkt[39] = 8'h00; arp_pkt[40] = 8'h00; arp_pkt[41] = 8'h63;
    send_rx_frame(arp_pkt, 42);
    repeat (10) begin
      @(posedge clk);
      check_cond(!m_axis_tx_tvalid, "ARP for foreign IP triggered spurious TX");
    end

    // 1b. Matching target IP (60-byte padded Ethernet ARP Request) -> 42-byte ARP Reply
    arp_pkt = new[60];
    for (int i = 0; i < 60; i++) arp_pkt[i] = 8'h00;
    for (int i = 0; i < 6; i++) begin
      arp_pkt[i]      = 8'hFF;
      arp_pkt[6 + i]  = sender_mac[(5 - i) * 8 +: 8];
      arp_pkt[22 + i] = sender_mac[(5 - i) * 8 +: 8];
    end
    arp_pkt[12] = 8'h08; arp_pkt[13] = 8'h06;
    arp_pkt[15] = 8'h01; arp_pkt[16] = 8'h08; arp_pkt[17] = 8'h00;
    arp_pkt[18] = 8'h06; arp_pkt[19] = 8'h04; arp_pkt[21] = 8'h01;
    for (int i = 0; i < 4; i++) begin
      arp_pkt[28 + i] = sender_ip[(3 - i) * 8 +: 8];
      arp_pkt[38 + i] = LOCAL_IP[(3 - i) * 8 +: 8];
    end
    fork
      send_rx_frame(arp_pkt, 60);
      capture_tx_packet(100, "ARP Reply");
    join
    check_cond(cap_len == 42, "ARP Reply length != 42");
    check_cond({cap_pkt[12], cap_pkt[13]} == 16'h0806, "ARP Reply EtherType != 0x0806");
    check_cond({cap_pkt[20], cap_pkt[21]} == 16'h0002, "ARP Reply opcode != 2");
    check_cond({cap_pkt[0], cap_pkt[1], cap_pkt[2], cap_pkt[3], cap_pkt[4], cap_pkt[5]} == sender_mac, "ARP dst MAC");
    check_cond({cap_pkt[22], cap_pkt[23], cap_pkt[24], cap_pkt[25], cap_pkt[26], cap_pkt[27]} == LOCAL_MAC, "ARP SHA");
    check_cond({cap_pkt[28], cap_pkt[29], cap_pkt[30], cap_pkt[31]} == LOCAL_IP, "ARP SPA");
    check_cond({cap_pkt[32], cap_pkt[33], cap_pkt[34], cap_pkt[35], cap_pkt[36], cap_pkt[37]} == sender_mac, "ARP THA");
    check_cond({cap_pkt[38], cap_pkt[39], cap_pkt[40], cap_pkt[41]} == sender_ip, "ARP TPA");
    tests_passed++;
    $display("[PASS] Test 1: ARP Responder (filtering + padded request -> valid ARP Reply)");
  endtask

  /* Test 2: Direct Replay Mode outbound OUCH Enter IOC ('O') prior to TCP handshake. */
  task automatic test_direct_replay_enter_ioc();
    ouch_tx_cmd_t cmd;
    cmd            = '0;
    cmd.valid      = 1'b1;
    cmd.cmd        = OUCH_CMD_ENTER_IOC;
    cmd.side       = SIDE_ASK;
    cmd.price      = 32'd1_751_200;
    cmd.shares     = 32'd250;
    cmd.new_token  = 32'h0000_0007;

    fork
      issue_ouch_cmd(cmd);
      capture_tx_packet(100, "Direct Enter IOC");
    join

    verify_tcp_ip_frame(106, 8'h18, "Direct Enter IOC");
    check_cond({cap_pkt[54], cap_pkt[55]} == 16'd50, "Enter IOC SoupBinTCP len");
    check_cond(cap_pkt[56] == "U", "Enter IOC SoupBinTCP type");
    check_cond(cap_pkt[57] == "O", "Enter IOC OUCH type");
    verify_tx_token(58, 32'h0000_0007, "Enter IOC token");
    check_cond(cap_pkt[72] == "S", "Enter IOC side != 'S'");
    check_cond({cap_pkt[73], cap_pkt[74], cap_pkt[75], cap_pkt[76]} == 32'd250, "Enter IOC shares");
    check_cond({cap_pkt[85], cap_pkt[86], cap_pkt[87], cap_pkt[88]} == 32'd1_751_200, "Enter IOC price");
    check_cond({cap_pkt[89], cap_pkt[90], cap_pkt[91], cap_pkt[92]} == 32'd0, "Enter IOC TIF != 0");
    check_cond(cap_pkt[97] == "N", "Enter IOC Display != 'N'");
    check_cond(cap_pkt[105] == "R", "Enter IOC CustomerType != 'R'");
    tests_passed++;
    $display("[PASS] Test 2: Direct Replay Mode OUCH Enter IOC + RFC 1071 Checksums");
  endtask

  /* Test 3: Passive TCP SYN -> SYN-ACK -> ACK handshake & SoupBinTCP Heartbeat ('H' -> 'R'). */
  task automatic test_tcp_handshake_and_heartbeat(output logic [31:0] host_seq_out);
    logic [7:0]  rx_pkt [];
    logic [7:0]  empty_pay [];
    logic [7:0]  hb_pay [];
    logic [31:0] dut_isn;
    empty_pay = new[0];

    // Send TCP SYN with 4-byte MSS option (24B TCP header)
    build_rx_tcp_pkt(rx_pkt, 32'h2000_1000, 32'd0, 8'h02, 4, empty_pay, 0, 2);
    fork
      send_rx_frame(rx_pkt, rx_pkt.size());
      capture_tx_packet(100, "TCP SYN-ACK");
    join
    verify_tcp_ip_frame(54, 8'h12, "TCP SYN-ACK");
    check_cond(!tcp_established_o, "tcp_established_o high before ACK");
    check_cond({cap_pkt[42], cap_pkt[43], cap_pkt[44], cap_pkt[45]} == 32'h2000_1001, "SYN-ACK ack_num");
    dut_isn = {cap_pkt[38], cap_pkt[39], cap_pkt[40], cap_pkt[41]};

    // Complete 3-way handshake with 60-byte padded ACK
    build_rx_tcp_pkt(rx_pkt, 32'h2000_1001, dut_isn + 32'd1, 8'h10, 0, empty_pay, 0, 6);
    send_rx_frame(rx_pkt, rx_pkt.size());
    repeat (4) @(posedge clk);
    check_cond(tcp_established_o, "tcp_established_o did not assert on ACK");

    // Send 60-byte padded SoupBinTCP Server Heartbeat ('H': 00 01 48)
    hb_pay    = new[3];
    hb_pay[0] = 8'h00;
    hb_pay[1] = 8'h01;
    hb_pay[2] = "H";
    build_rx_tcp_pkt(rx_pkt, 32'h2000_1001, dut_isn + 32'd1, 8'h18, 0, hb_pay, 3, 3);
    fork
      send_rx_frame(rx_pkt, rx_pkt.size());
      capture_tx_packet(100, "SoupBinTCP Client Heartbeat");
    join
    verify_tcp_ip_frame(57, 8'h18, "SoupBinTCP Client Heartbeat");
    check_cond({cap_pkt[42], cap_pkt[43], cap_pkt[44], cap_pkt[45]} == 32'h2000_1004, "HB reply ack_num");
    check_cond({cap_pkt[54], cap_pkt[55], cap_pkt[56]} == {8'h00, 8'h01, 8'h52}, "HB reply payload != 00 01 'R'");

    host_seq_out = 32'h2000_1004;
    tests_passed++;
    $display("[PASS] Test 3: TCP 3-Way Handshake + Padded Server Heartbeat ('H' -> 'R') + Checksums");
  endtask

  /* Test 4: Outbound Enter Limit ('O'), Cancel ('X'), and Replace IOC ('U') under AXI backpressure. */
  task automatic test_outbound_templates_backpressured();
    ouch_tx_cmd_t cmd;
    logic [31:0]  seq0;
    logic [31:0]  seq1;
    logic [31:0]  seq2;

    backpressure_en = 1'b1;

    // 4a. Enter Limit ('O', 49B -> 106B Ethernet)
    cmd           = '0;
    cmd.valid     = 1'b1;
    cmd.cmd       = OUCH_CMD_ENTER_LIMIT;
    cmd.side      = SIDE_BID;
    cmd.price     = 32'd1_750_500;
    cmd.shares    = 32'd100;
    cmd.new_token = 32'hCAFE_0001;
    fork
      issue_ouch_cmd(cmd);
      capture_tx_packet(300, "Enter Limit");
    join
    verify_tcp_ip_frame(106, 8'h18, "Enter Limit");
    seq0 = {cap_pkt[38], cap_pkt[39], cap_pkt[40], cap_pkt[41]};
    check_cond({cap_pkt[54], cap_pkt[55], cap_pkt[56], cap_pkt[57]} == {8'h00, 8'd50, 8'h55, 8'h4F}, "Enter Limit hdr");
    verify_tx_token(58, 32'hCAFE_0001, "Enter Limit token");
    check_cond(cap_pkt[72] == "B", "Enter Limit side != 'B'");
    check_cond({cap_pkt[73], cap_pkt[74], cap_pkt[75], cap_pkt[76]} == 32'd100, "Enter Limit shares");
    check_cond({cap_pkt[77], cap_pkt[78], cap_pkt[79], cap_pkt[80]} == "AAPL", "Enter Limit stock[0..3]");
    check_cond({cap_pkt[85], cap_pkt[86], cap_pkt[87], cap_pkt[88]} == 32'd1_750_500, "Enter Limit price");
    check_cond({cap_pkt[89], cap_pkt[90], cap_pkt[91], cap_pkt[92]} == 32'd99999, "Enter Limit TIF != 99999");
    check_cond({cap_pkt[93], cap_pkt[94], cap_pkt[95], cap_pkt[96]} == "T3HF", "Enter Limit Firm != T3HF");
    check_cond(cap_pkt[97] == "Y", "Enter Limit Display != 'Y'");
    check_cond({cap_pkt[98], cap_pkt[99]} == "PN", "Enter Limit Cap/ISO");
    check_cond({cap_pkt[100], cap_pkt[101], cap_pkt[102], cap_pkt[103]} == 32'd0, "Enter Limit MinQty");
    check_cond({cap_pkt[104], cap_pkt[105]} == "NR", "Enter Limit Cross/Cust");

    // 4b. Cancel Order ('X', 19B -> 76B Ethernet)
    cmd            = '0;
    cmd.valid      = 1'b1;
    cmd.cmd        = OUCH_CMD_CANCEL;
    cmd.orig_token = 32'hCAFE_0001;
    fork
      issue_ouch_cmd(cmd);
      capture_tx_packet(300, "Cancel Order");
    join
    verify_tcp_ip_frame(76, 8'h18, "Cancel Order");
    seq1 = {cap_pkt[38], cap_pkt[39], cap_pkt[40], cap_pkt[41]};
    check_cond(seq1 == (seq0 + 32'd52), "Cancel TCP seq continuity");
    check_cond({cap_pkt[54], cap_pkt[55], cap_pkt[56], cap_pkt[57]} == {8'h00, 8'd20, 8'h55, 8'h58}, "Cancel hdr");
    verify_tx_token(58, 32'hCAFE_0001, "Cancel orig_token");
    check_cond({cap_pkt[72], cap_pkt[73], cap_pkt[74], cap_pkt[75]} == 32'd0, "Cancel shares != 0");

    // 4c. Replace Order IOC ('U', 47B -> 104B Ethernet)
    cmd            = '0;
    cmd.valid      = 1'b1;
    cmd.cmd        = OUCH_CMD_REPLACE_IOC;
    cmd.orig_token = 32'hCAFE_0001;
    cmd.new_token  = 32'hCAFE_0002;
    cmd.shares     = 32'd100;
    cmd.price      = 32'd1_750_400;
    fork
      issue_ouch_cmd(cmd);
      capture_tx_packet(300, "Replace IOC");
    join
    verify_tcp_ip_frame(104, 8'h18, "Replace IOC");
    seq2 = {cap_pkt[38], cap_pkt[39], cap_pkt[40], cap_pkt[41]};
    check_cond(seq2 == (seq1 + 32'd22), "Replace TCP seq continuity");
    check_cond({cap_pkt[54], cap_pkt[55], cap_pkt[56], cap_pkt[57]} == {8'h00, 8'd48, 8'h55, 8'h55}, "Replace hdr");
    verify_tx_token(58, 32'hCAFE_0001, "Replace orig_token");
    verify_tx_token(72, 32'hCAFE_0002, "Replace new_token");
    check_cond({cap_pkt[86], cap_pkt[87], cap_pkt[88], cap_pkt[89]} == 32'd100, "Replace shares");
    check_cond({cap_pkt[90], cap_pkt[91], cap_pkt[92], cap_pkt[93]} == 32'd1_750_400, "Replace price");
    check_cond({cap_pkt[94], cap_pkt[95], cap_pkt[96], cap_pkt[97]} == 32'd0, "Replace TIF != 0");
    check_cond({cap_pkt[98], cap_pkt[99]} == "NN", "Replace Display/ISO != NN");
    check_cond({cap_pkt[100], cap_pkt[101], cap_pkt[102], cap_pkt[103]} == 32'd0, "Replace MinQty != 0");

    backpressure_en = 1'b0;
    @(posedge clk);
    tests_passed++;
    $display("[PASS] Test 4: Outbound OUCH 'O' Limit, 'X' Cancel, 'U' Replace-IOC under AXI Backpressure");
  endtask

  /* Test 5: Inbound OUCH 4.2 ('A', 'E', and packed 'U'+'C'+'J' in a single TCP segment). */
  task automatic test_inbound_ouch_parsing(input logic [31:0] start_seq);
    logic [7:0]   stream_q [$];
    logic [7:0]   pay_arr [];
    logic [7:0]   rx_pkt [];
    logic [31:0]  cur_seq;
    ouch_rx_evt_t ev;

    cur_seq = start_seq;
    rx_evt_q.delete();

    // 5a. Single 'A' (Order Accepted, 66B -> 69B SoupBinTCP)
    stream_q.delete();
    append_soup_ouch_msg(stream_q, "A", 66, 32'hCAFE_0001, 64'h0123_4567_89AB_CDEF, 32'd100, 32'd1_750_500);
    pay_arr = new[stream_q.size()];
    foreach (stream_q[i]) pay_arr[i] = stream_q[i];
    build_rx_tcp_pkt(rx_pkt, cur_seq, 32'h0100_0000, 8'h18, 0, pay_arr, pay_arr.size(), 0);
    cur_seq += 32'(pay_arr.size());
    fork
      send_rx_frame(rx_pkt, rx_pkt.size());
      capture_tx_packet(150, "ACK for OUCH A");
    join
    verify_tcp_ip_frame(54, 8'h10, "ACK for OUCH A");
    check_cond({cap_pkt[42], cap_pkt[43], cap_pkt[44], cap_pkt[45]} == cur_seq, "ACK seq after OUCH A");
    check_cond(rx_evt_q.size() == 1, "Expected 1 OUCH_EVT_ACCEPTED");
    ev = rx_evt_q.pop_front();
    check_cond(ev.valid && (ev.evt == OUCH_EVT_ACCEPTED), "evt != OUCH_EVT_ACCEPTED");
    check_cond(ev.token == 32'hCAFE_0001, "OUCH A token");
    check_cond(ev.order_ref == 64'h0123_4567_89AB_CDEF, "OUCH A order_ref");
    check_cond((ev.exec_shares == 32'd0) && (ev.exec_price == 32'd0), "OUCH A unused fields");

    // 5b. Single 'E' (Order Executed, 40B -> 43B SoupBinTCP)
    stream_q.delete();
    append_soup_ouch_msg(stream_q, "E", 40, 32'hCAFE_0001, 64'd0, 32'd100, 32'd1_750_500);
    pay_arr = new[stream_q.size()];
    foreach (stream_q[i]) pay_arr[i] = stream_q[i];
    build_rx_tcp_pkt(rx_pkt, cur_seq, 32'h0100_0000, 8'h18, 0, pay_arr, pay_arr.size(), 0);
    cur_seq += 32'(pay_arr.size());
    fork
      send_rx_frame(rx_pkt, rx_pkt.size());
      capture_tx_packet(150, "ACK for OUCH E");
    join
    verify_tcp_ip_frame(54, 8'h10, "ACK for OUCH E");
    check_cond({cap_pkt[42], cap_pkt[43], cap_pkt[44], cap_pkt[45]} == cur_seq, "ACK seq after OUCH E");
    check_cond(rx_evt_q.size() == 1, "Expected 1 OUCH_EVT_EXECUTED");
    ev = rx_evt_q.pop_front();
    check_cond(ev.valid && (ev.evt == OUCH_EVT_EXECUTED), "evt != OUCH_EVT_EXECUTED");
    check_cond(ev.token == 32'hCAFE_0001, "OUCH E token");
    check_cond(ev.exec_shares == 32'd100, "OUCH E exec_shares");
    check_cond(ev.exec_price == 32'd1_750_500, "OUCH E exec_price");

    // 5c. Multi-packet TCP segment: 'U' (80B) + 'C' (28B) + 'J' (24B) packed back-to-back
    stream_q.delete();
    append_soup_ouch_msg(stream_q, "U", 80, 32'hCAFE_0002, 64'hFEDC_BA98_7654_3210, 32'd100, 32'd1_750_400);
    append_soup_ouch_msg(stream_q, "C", 28, 32'hCAFE_0002, 64'd0, 32'd75, 32'd0);
    append_soup_ouch_msg(stream_q, "J", 24, 32'hCAFE_0003, 64'd0, 32'd0, 32'd0);
    pay_arr = new[stream_q.size()];
    foreach (stream_q[i]) pay_arr[i] = stream_q[i];
    build_rx_tcp_pkt(rx_pkt, cur_seq, 32'h0100_0000, 8'h18, 0, pay_arr, pay_arr.size(), 0);
    cur_seq += 32'(pay_arr.size());
    fork
      send_rx_frame(rx_pkt, rx_pkt.size());
      capture_tx_packet(200, "ACK for packed OUCH U+C+J");
    join
    repeat (6) @(posedge clk);
    verify_tcp_ip_frame(54, 8'h10, "ACK for packed OUCH U+C+J");
    check_cond({cap_pkt[42], cap_pkt[43], cap_pkt[44], cap_pkt[45]} == cur_seq, "ACK seq after U+C+J");
    check_cond(rx_evt_q.size() == 3, $sformatf("Expected 3 OUCH events, got %0d", rx_evt_q.size()));

    ev = rx_evt_q.pop_front();
    check_cond(ev.valid && (ev.evt == OUCH_EVT_REPLACED), "evt[0] != OUCH_EVT_REPLACED");
    check_cond(ev.token == 32'hCAFE_0002, "OUCH U token");
    check_cond(ev.order_ref == 64'hFEDC_BA98_7654_3210, "OUCH U order_ref");

    ev = rx_evt_q.pop_front();
    check_cond(ev.valid && (ev.evt == OUCH_EVT_CANCELED), "evt[1] != OUCH_EVT_CANCELED");
    check_cond(ev.token == 32'hCAFE_0002, "OUCH C token");
    check_cond(ev.exec_shares == 32'd75, "OUCH C decrement_shares");

    ev = rx_evt_q.pop_front();
    check_cond(ev.valid && (ev.evt == OUCH_EVT_REJECTED), "evt[2] != OUCH_EVT_REJECTED");
    check_cond(ev.token == 32'hCAFE_0003, "OUCH J token");

    tests_passed++;
    $display("[PASS] Test 5: Inbound OUCH 'A', 'E', and Multi-Message Packed 'U'+'C'+'J' + TCP ACKs");
  endtask

  initial begin
    logic [31:0] host_seq;
    rst_n            = 1'b0;
    ouch_tx_i        = '0;
    s_axis_rx_tdata  = 64'd0;
    s_axis_rx_tkeep  = 8'h00;
    s_axis_rx_tvalid = 1'b0;
    s_axis_rx_tlast  = 1'b0;
    backpressure_en  = 1'b0;
    tests_passed     = 0;

    repeat (8) @(posedge clk);
    rst_n = 1'b1;
    repeat (4) @(posedge clk);

    test_arp_responder();
    test_direct_replay_enter_ioc();
    test_tcp_handshake_and_heartbeat(host_seq);
    test_outbound_templates_backpressured();
    test_inbound_ouch_parsing(host_seq);

    $display("==================================================================");
    $display("ALL %0d/5 tb_ouch_io TEST SUITES PASSED (RFC 1071 IPv4/TCP == 0xFFFF)", tests_passed);
    $display("==================================================================");
    $finish;
  end

endmodule
