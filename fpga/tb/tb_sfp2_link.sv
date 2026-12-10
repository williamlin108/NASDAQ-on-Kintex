`timescale 1ns / 1ps
/*
 * tb_sfp2_link: self-checking testbench for the SFP 2 link (sfp2_rx, sfp2_tx, sfp2_tx_cdc).
 *
 * Host -> FPGA: the testbench builds Ethernet/IPv4/UDP frames (its own CRC-32 and IPv4
 * checksum), encodes them as XGMII and feeds them through eth_rx_mac into sfp2_rx. Checks:
 *   - nothing is transmitted before the host is known (orders are dropped and counted)
 *   - HELLO teaches the host MAC/IP; TRADE on/off; RESET gives one ctrl_rst_req pulse
 *   - OUCH Accepted / Executed / Canceled become the right ouch_evt_t fields
 *   - wrong port, wrong IP, non-IPv4 and short messages are dropped and counted
 * FPGA -> host: sfp2_tx's XGMII output is looped into a second eth_rx_mac (which checks the
 * preamble, FCS and framing; any fault fails the test) and the frames are decoded here:
 *   - Enter Order 'O' and Cancel 'X' with every field, in request order
 *   - telemetry from a log record, and a heartbeat (HB_W is small here)
 *   - Ethernet/IPv4/UDP headers: addresses, lengths, IPv4 checksum, 60-byte minimum
 *   - back-to-back requests (queue) and an order burst larger than the queue
 *   - latency: cycles from an order request to its /S/ word leaving sfp2_tx_cdc (prebuilt
 *     frames + cut-through), for an order sent straight from req and for one behind telemetry
 *   - the clock-crossing FIFO never runs dry mid-frame (no underruns)
 */
// Testbench helper code packs ints into byte queues; widths are checked by the values.
/* verilator lint_off BLKSEQ */
/* verilator lint_off WIDTHEXPAND */
/* verilator lint_off WIDTHTRUNC */
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off PROCASSINIT */
module tb_sfp2_link;
  import tracker_pkg::*;

  localparam logic [47:0] FPGA_MAC  = 48'h02_00_00_4B_55_33;
  localparam logic [31:0] FPGA_IP   = 32'hC0A8_0A02;
  localparam logic [47:0] HOST_MAC  = 48'hEC_0D_9A_11_22_33;
  localparam logic [31:0] HOST_IP   = 32'hC0A8_0A01;
  localparam logic [63:0] SYMBOL    = "QQQ     ";

  typedef byte unsigned bytes_t[$];

  logic clk;
  logic rst_link;

  // ---------------------------------------------------------------- host -> FPGA side
  logic [63:0] rxd;
  logic [7:0]  rxc;
  logic [63:0] r_tdata;
  logic [7:0]  r_tkeep;
  logic        r_tlast, r_tvalid, r_bad;
  fault_code_e r_code;

  ouch_evt_t   evt;
  logic        evt_valid;
  logic        host_valid, ctrl_rst_req, ctrl_trade_enable;
  logic [47:0] host_mac;
  logic [31:0] host_ip;
  logic [15:0] rx_ouch, rx_dropped, rx_bad;

  eth_rx_mac u_rmac (.clk, .rst(rst_link), .xgmii_rxd(rxd), .xgmii_rxc(rxc),
                     .m_tdata(r_tdata), .m_tkeep(r_tkeep), .m_tlast(r_tlast),
                     .m_tvalid(r_tvalid), .m_tready(1'b1), .fault_req(r_bad),
                     .fault_code(r_code));

  sfp2_rx #(.FPGA_IP(FPGA_IP)) u_rx (
    .clk, .rst_link, .s_tdata(r_tdata), .s_tkeep(r_tkeep), .s_tlast(r_tlast),
    .s_tvalid(r_tvalid), .mac_bad(r_bad), .evt, .evt_valid, .host_valid, .host_mac,
    .host_ip, .ctrl_rst_req, .ctrl_trade_enable, .rx_ouch, .rx_dropped, .rx_bad);

  // ---------------------------------------------------------------- FPGA -> host side
  order_req_t  req;
  logic        req_valid;
  log_rec_t    log_rec;
  logic        log_valid;
  logic        wr_en, prog_full;
  logic [76:0] wr_data;
  logic [15:0] ouch_sent, ouch_drops, telem_drops;
  logic [63:0] txd;
  logic [7:0]  txc;
  logic [15:0] underruns;

  sfp2_tx #(.FPGA_MAC(FPGA_MAC), .FPGA_IP(FPGA_IP), .SYMBOL(SYMBOL), .HB_W(12)) u_tx (
    .clk, .rst_link, .host_valid, .host_mac, .host_ip, .req, .req_valid, .log_rec, .log_valid,
    .bid_valid(1'b1), .bid_price(32'd2_120_100), .ask_valid(1'b1), .ask_price(32'd2_120_200),
    .dec_state(3'd2), .position(32'd100), .last_volume(32'd4321), .fault(1'b0),
    .fault_code(FC_NONE), .trade_enable(ctrl_trade_enable), .rx_bad(rx_bad),
    .fifo_wr_en(wr_en), .fifo_wr_data(wr_data), .fifo_prog_full(prog_full),
    .ouch_sent, .ouch_drops, .telem_drops);

  sfp2_tx_cdc u_cdc (.wr_clk(clk), .wr_rst(rst_link), .wr_en, .wr_data, .prog_full,
                     .rd_clk(clk), .rd_rst(rst_link), .xgmii_txd(txd), .xgmii_txc(txc),
                     .underruns);

  // Latency probe: cycle count, and the cycle each /S/ word leaves the CDC.
  longint cyc = 0;
  longint sof_cycles[$];
  always @(posedge clk) begin
    cyc++;
    if (!rst_link && txc[0] && txd[7:0] == 8'hFB) sof_cycles.push_back(cyc);
  end

  logic [63:0] l_tdata;
  logic [7:0]  l_tkeep;
  logic        l_tlast, l_tvalid, l_bad;
  fault_code_e l_code;

  eth_rx_mac u_lmac (.clk, .rst(rst_link), .xgmii_rxd(txd), .xgmii_rxc(txc),
                     .m_tdata(l_tdata), .m_tkeep(l_tkeep), .m_tlast(l_tlast),
                     .m_tvalid(l_tvalid), .m_tready(1'b1), .fault_req(l_bad),
                     .fault_code(l_code));

  // ---------------------------------------------------------------- bookkeeping
  int checks = 0;
  int fails  = 0;

  task automatic check(input string what, input longint got_v, input longint exp_v);
    checks++;
    if (got_v !== exp_v) begin
      fails++;
      $display("  MISMATCH %s: got %0d (0x%0h), expected %0d (0x%0h)", what, got_v, got_v,
               exp_v, exp_v);
    end
  endtask

  always begin
    clk = 1'b0; #5;
    clk = 1'b1; #5;
  end

  initial begin
    #2000000;
    $display("FAIL tb_sfp2_link: timeout");
    $fatal(1);
  end

  // Frames the FPGA sent, reassembled from the loopback MAC (bytes, FCS stripped).
  bytes_t tx_frames[$];
  bytes_t cur;
  int     lmac_faults = 0;

  always @(posedge clk) begin
    if (!rst_link) begin
      if (l_bad) lmac_faults++;
      if (l_tvalid) begin
        for (int i = 0; i < 8; i++) if (l_tkeep[i]) cur.push_back(l_tdata[8*i +: 8]);
        if (l_tlast) begin
          tx_frames.push_back(cur);
          cur = {};
        end
      end
    end
  end

  // OUCH events seen by the core.
  ouch_evt_t evts[$];
  int        rst_pulses = 0;
  always @(posedge clk) begin
    if (!rst_link && evt_valid) evts.push_back(evt);
    if (!rst_link && ctrl_rst_req) rst_pulses++;
  end

  // ---------------------------------------------------------------- frame helpers
  function automatic void put_be(ref bytes_t b, input longint v, input int n);
    for (int i = n - 1; i >= 0; i--) b.push_back(8'(v >> (8 * i)));
  endfunction

  function automatic longint get_be(input bytes_t b, input int off, input int n);
    longint v = 0;
    for (int i = 0; i < n; i++) v = (v << 8) | longint'(b[off + i]);
    return v;
  endfunction

  function automatic logic [31:0] crc32(const ref bytes_t b);
    logic [31:0] c = 32'hFFFF_FFFF;
    foreach (b[i]) begin
      for (int j = 0; j < 8; j++) c = {1'b0, c[31:1]} ^ ({32{c[0] ^ b[i][j]}} & 32'hEDB8_8320);
    end
    return ~c;
  endfunction

  function automatic logic [15:0] ip_csum(const ref bytes_t b, input int off);
    logic [31:0] s = 0;
    for (int i = 0; i < 10; i++) s += {16'd0, b[off + 2*i], b[off + 2*i + 1]};
    s = {16'd0, s[15:0]} + {16'd0, s[31:16]};
    s = {16'd0, s[15:0]} + {16'd0, s[31:16]};
    return ~s[15:0];
  endfunction

  // Builds a host frame: Ethernet + IPv4 + UDP + payload (+ pad), with a correct IP checksum.
  function automatic bytes_t mk_frame(input logic [31:0] dst_ip, input logic [15:0] dport,
                                      input bytes_t pay, input logic [15:0] etype = 16'h0800);
    bytes_t f;
    logic [15:0] cs;
    put_be(f, longint'(FPGA_MAC), 6);
    put_be(f, longint'(HOST_MAC), 6);
    put_be(f, longint'(etype), 2);
    put_be(f, 64'h45, 1); put_be(f, 0, 1);
    put_be(f, 28 + pay.size(), 2);
    put_be(f, 0, 2); put_be(f, 64'h4000, 2); put_be(f, 64, 1); put_be(f, 17, 1);
    put_be(f, 0, 2);
    put_be(f, longint'(HOST_IP), 4);
    put_be(f, longint'(dst_ip), 4);
    put_be(f, 4001, 2); put_be(f, longint'(dport), 2);
    put_be(f, 8 + pay.size(), 2); put_be(f, 0, 2);
    foreach (pay[i]) f.push_back(pay[i]);
    while (f.size() < 60) f.push_back(0);
    cs = ip_csum(f, 14);
    f[24] = cs[15:8];
    f[25] = cs[7:0];
    return f;
  endfunction

  // Sends a frame on the host -> FPGA XGMII bus: /S/ + preamble + SFD, data, FCS, /T/, idle.
  task automatic send_xgmii(input bytes_t frame);
    bytes_t w;
    logic [31:0] fcs;
    fcs = crc32(frame);
    w = frame;
    for (int i = 0; i < 4; i++) w.push_back(fcs[8*i +: 8]);
    @(negedge clk);
    rxd = {8'hD5, {6{8'h55}}, 8'hFB};
    rxc = 8'h01;
    for (int base = 0; base <= w.size(); base += 8) begin
      @(negedge clk);
      for (int i = 0; i < 8; i++) begin
        int p = base + i;
        if (p < w.size()) begin
          rxd[8*i +: 8] = w[p]; rxc[i] = 1'b0;
        end else if (p == w.size()) begin
          rxd[8*i +: 8] = 8'hFD; rxc[i] = 1'b1;
        end else begin
          rxd[8*i +: 8] = 8'h07; rxc[i] = 1'b1;
        end
      end
    end
    @(negedge clk);
    rxd = {8{8'h07}};
    rxc = 8'hFF;
    repeat (3) @(negedge clk);
  endtask

  function automatic bytes_t ctrl_pay(input int cmd, input int arg);
    bytes_t p;
    p = '{8'h43, 8'd1, 8'(cmd), 8'(arg)};
    return p;
  endfunction

  function automatic bytes_t ouch_a(input int tok, input longint ref_num, input int qty,
                                    input int px);
    bytes_t p;
    put_be(p, 64'h41, 1); put_be(p, 64'h0102030405060708, 8); put_be(p, tok, 4);
    put_be(p, 64'h42, 1); put_be(p, qty, 4);
    put_be(p, longint'(SYMBOL), 8); put_be(p, px, 8);
    put_be(p, 64'h30, 1); put_be(p, 64'h59, 1); put_be(p, ref_num, 8);
    put_be(p, 64'h50, 1); put_be(p, 64'h4E, 1); put_be(p, 64'h4E, 1); put_be(p, 64'h4C, 1);
    for (int i = 0; i < 14; i++) p.push_back(8'h20);
    put_be(p, 0, 2);
    return p;
  endfunction

  function automatic bytes_t ouch_e(input int tok, input int qty, input int px);
    bytes_t p;
    put_be(p, 64'h45, 1); put_be(p, 1, 8); put_be(p, tok, 4); put_be(p, qty, 4);
    put_be(p, px, 8); put_be(p, 64'h41, 1); put_be(p, 77, 8); put_be(p, 0, 2);
    return p;
  endfunction

  function automatic bytes_t ouch_c(input int tok, input int qty);
    bytes_t p;
    put_be(p, 64'h43, 1); put_be(p, 1, 8); put_be(p, tok, 4); put_be(p, qty, 4);
    put_be(p, 64'h55, 1); put_be(p, 0, 2);
    return p;
  endfunction

  task automatic pulse_req(input bit cancel, input int tok, input bit side, input int qty,
                           input int px);
    @(negedge clk);
    req.is_cancel = cancel; req.token = tok; req.side = side; req.shares = qty; req.price = px;
    req_valid = 1'b1;
    @(negedge clk);
    req_valid = 1'b0;
  endtask

  task automatic wait_frames(input int n);
    int guard = 0;
    while (tx_frames.size() < n && guard < 20000) begin
      @(negedge clk);
      guard++;
    end
  endtask

  // Checks the Ethernet/IPv4/UDP envelope of an FPGA frame; returns the payload offset.
  task automatic check_envelope(input string tag, const ref bytes_t f, input int sport,
                                input int dport, input int plen);
    check({tag, " length >= 60"}, longint'(f.size() >= 60), 1);
    check({tag, " dst mac"}, get_be(f, 0, 6), longint'(HOST_MAC));
    check({tag, " src mac"}, get_be(f, 6, 6), longint'(FPGA_MAC));
    check({tag, " ethertype"}, get_be(f, 12, 2), 16'h0800);
    check({tag, " ver/ihl"}, get_be(f, 14, 1), 8'h45);
    check({tag, " ip total len"}, get_be(f, 16, 2), 28 + plen);
    check({tag, " proto"}, get_be(f, 23, 1), 17);
    check({tag, " ip csum"}, longint'(ip_csum(f, 14)), 0);
    check({tag, " src ip"}, get_be(f, 26, 4), longint'(FPGA_IP));
    check({tag, " dst ip"}, get_be(f, 30, 4), longint'(HOST_IP));
    check({tag, " sport"}, get_be(f, 34, 2), sport);
    check({tag, " dport"}, get_be(f, 36, 2), dport);
    check({tag, " udp len"}, get_be(f, 38, 2), 8 + plen);
  endtask

  // ---------------------------------------------------------------- the test
  initial begin
    bytes_t f;
    rxd = {8{8'h07}}; rxc = 8'hFF;
    req = '0; req_valid = 1'b0; log_rec = '0; log_valid = 1'b0;
    rst_link = 1'b1;
    repeat (5) @(negedge clk);
    rst_link = 1'b0;
    repeat (5) @(negedge clk);

    // 1. Before HELLO: an order is dropped, nothing is sent.
    pulse_req(1'b0, 1, 1'b1, 100, 2_120_100);
    repeat (200) @(negedge clk);
    check("no tx before hello", tx_frames.size(), 0);
    check("ouch drop before hello", ouch_drops, 1);

    // 2. Frames that must be dropped: wrong port, wrong IP, not IPv4, short OUCH.
    send_xgmii(mk_frame(FPGA_IP, 16'd5555, ctrl_pay(1, 0)));
    send_xgmii(mk_frame(32'hC0A8_0A63, 16'd4003, ctrl_pay(1, 0)));
    send_xgmii(mk_frame(FPGA_IP, 16'd4003, ctrl_pay(1, 0), 16'h86DD));
    begin
      bytes_t shortp;
      shortp = ouch_e(5, 1, 1);
      shortp = shortp[0:10];
      send_xgmii(mk_frame(FPGA_IP, 16'd4000, shortp));
    end
    repeat (10) @(negedge clk);
    check("dropped count", rx_dropped, 4);
    check("host still unknown", host_valid, 0);

    // 3. HELLO, TRADE on, RESET.
    send_xgmii(mk_frame(FPGA_IP, 16'd4003, ctrl_pay(1, 0)));
    repeat (5) @(negedge clk);
    check("host_valid", host_valid, 1);
    check("host mac", longint'(host_mac), longint'(HOST_MAC));
    check("host ip", longint'(host_ip), longint'(HOST_IP));
    send_xgmii(mk_frame(FPGA_IP, 16'd4003, ctrl_pay(3, 1)));
    repeat (5) @(negedge clk);
    check("trade enable on", ctrl_trade_enable, 1);
    send_xgmii(mk_frame(FPGA_IP, 16'd4003, ctrl_pay(2, 0)));
    repeat (5) @(negedge clk);
    check("reset pulses", rst_pulses, 1);
    check("trade enable kept over reset cmd", ctrl_trade_enable, 1);

    // 4. OUCH replies -> events.
    send_xgmii(mk_frame(FPGA_IP, 16'd4000, ouch_a(7, 64'h0000_0001_2345_6789, 100, 2_120_100)));
    send_xgmii(mk_frame(FPGA_IP, 16'd4000, ouch_e(7, 60, 2_120_100)));
    send_xgmii(mk_frame(FPGA_IP, 16'd4000, ouch_c(7, 40)));
    repeat (10) @(negedge clk);
    check("event count", evts.size(), 3);
    if (evts.size() == 3) begin
      check("A kind", evts[0].kind, OUCH_ACCEPTED);
      check("A token", evts[0].token, 7);
      check("A ref", longint'(evts[0].order_ref), 64'h0000_0001_2345_6789);
      check("A shares", evts[0].shares, 100);
      check("A price", evts[0].price, 2_120_100);
      check("E kind", evts[1].kind, OUCH_EXECUTED);
      check("E token", evts[1].token, 7);
      check("E shares", evts[1].shares, 60);
      check("E price", evts[1].price, 2_120_100);
      check("C kind", evts[2].kind, OUCH_CANCELED);
      check("C token", evts[2].token, 7);
      check("C shares", evts[2].shares, 40);
    end
    check("rx_ouch", rx_ouch, 3);
    check("rx_bad", rx_bad, 0);

    // 5. FPGA -> host: an Enter Order and a Cancel, back to back.
    begin
      longint t_req;
      int      n0;
      n0 = sof_cycles.size();
      @(negedge clk);
      t_req = cyc + 1;                   // req_valid is sampled at the next posedge
      req.is_cancel = 1'b0; req.token = 8; req.side = 1'b1; req.shares = 100;
      req.price = 2_120_100; req_valid = 1'b1;
      @(negedge clk);
      req_valid = 1'b0;
      pulse_req(1'b1, 8, 1'b1, 0, 0);
      wait_frames(2);
      // req sampled at edge t_req: frame loaded and preamble registered there, written into
      // the FIFO at t_req+1, START_WORDS (4) words in after t_req+4, the reader registers /S/
      // at t_req+5, and the probe sees it at t_req+6. (Before prebuilt frames: about 30.)
      if (sof_cycles.size() > n0)
        check("order req -> /S/ on the wire (cycles)", sof_cycles[n0] - t_req, 6);
    end
    check("tx frames after O+X", tx_frames.size(), 2);
    if (tx_frames.size() >= 2) begin
      f = tx_frames[0];
      check_envelope("O", f, 4000, 4001, 47);
      check("O type", get_be(f, 42, 1), 8'h4F);
      check("O token", get_be(f, 43, 4), 8);
      check("O side", get_be(f, 47, 1), 8'h42);
      check("O qty", get_be(f, 48, 4), 100);
      check("O symbol", get_be(f, 52, 8), longint'(SYMBOL));
      check("O price", get_be(f, 60, 8), 2_120_100);
      check("O tif", get_be(f, 68, 1), 8'h30);
      check("O display", get_be(f, 69, 1), 8'h59);
      check("O capacity", get_be(f, 70, 1), 8'h50);
      check("O clordid", get_be(f, 73, 8), 64'h2020202020202020);
      check("O appendage", get_be(f, 87, 2), 0);
      f = tx_frames[1];
      check_envelope("X", f, 4000, 4001, 11);
      check("X size padded", f.size(), 60);
      check("X type", get_be(f, 42, 1), 8'h58);
      check("X token", get_be(f, 43, 4), 8);
      check("X qty", get_be(f, 47, 4), 0);
      check("X pad zero", get_be(f, 53, 7), 0);
    end

    // 6. Telemetry from a log record.
    @(negedge clk);
    log_rec.ts = 48'h1234_5678_9ABC; log_rec.both_sides = 1'b1; log_rec.spread = 100;
    log_rec.shares_before = 300; log_rec.shares_after = 500;
    log_valid = 1'b1;
    @(negedge clk);
    log_valid = 1'b0;
    wait_frames(3);
    if (tx_frames.size() >= 3) begin
      f = tx_frames[2];
      check_envelope("T", f, 4002, 4002, 48);
      check("T magic", get_be(f, 42, 1), 8'h54);
      check("T version", get_be(f, 43, 1), 1);
      check("T seq (0-based)", get_be(f, 44, 4), 0);
      check("T ts", get_be(f, 48, 6), 64'h1234_5678_9ABC);
      check("T flags", get_be(f, 54, 1), 8'b0001_0111);   // trade, ask, bid, both
      check("T state", get_be(f, 56, 1), 2);
      check("T bid", get_be(f, 58, 4), 2_120_100);
      check("T ask", get_be(f, 62, 4), 2_120_200);
      check("T spread", get_be(f, 66, 4), 100);
      check("T before", get_be(f, 70, 4), 300);
      check("T after", get_be(f, 74, 4), 500);
      check("T position", get_be(f, 78, 4), 100);
      check("T last vol", get_be(f, 82, 4), 4321);
    end

    // 7. Heartbeat (HB_W = 12: every 4096 cycles) carries flag bit 5.
    repeat (4200) @(negedge clk);
    check("heartbeat sent", longint'(tx_frames.size() >= 4), 1);
    if (tx_frames.size() >= 4) check("hb flag", (get_be(tx_frames[3], 54, 1) >> 5) & 1, 1);

    // 8. Burst of 6 orders in 6 cycles: 4 queue, 1 may leave while queuing; none corrupt.
    begin
      automatic int before_n = tx_frames.size();
      automatic int drops0 = ouch_drops;
      automatic int sent0 = ouch_sent;
      for (int i = 0; i < 6; i++) begin
        @(negedge clk);
        req.is_cancel = 1'b0; req.token = 20 + i; req.side = i[0]; req.shares = 100 + i;
        req.price = 2_120_000 + i; req_valid = 1'b1;
      end
      @(negedge clk);
      req_valid = 1'b0;
      repeat (600) @(negedge clk);
      check("burst sent + dropped", (ouch_sent - sent0) + (ouch_drops - drops0), 6);
      for (int i = before_n; i < tx_frames.size(); i++) begin
        if (get_be(tx_frames[i], 42, 1) == 8'h4F) begin
          automatic int tok = int'(get_be(tx_frames[i], 43, 4));
          check($sformatf("burst tok %0d qty", tok), get_be(tx_frames[i], 48, 4), 100 + tok - 20);
          check($sformatf("burst tok %0d px", tok), get_be(tx_frames[i], 64, 4), 2_120_000 + tok - 20);
          check($sformatf("burst tok %0d side", tok), get_be(tx_frames[i], 47, 1),
                (((tok - 20) % 2) != 0) ? 8'h42 : 8'h53);
        end
      end
    end

    // 9. An order that arrives while a telemetry frame is going out follows it on the wire
    //    with only the inter-frame gap (13 telemetry words + GAP 2 idle words).
    begin
      int n0, nf0;
      repeat (50) @(negedge clk);
      n0  = sof_cycles.size();
      nf0 = tx_frames.size();
      @(negedge clk);
      log_rec.ts = 48'h1; log_valid = 1'b1;
      @(negedge clk);
      log_valid = 1'b0;
      repeat (3) @(negedge clk);       // telemetry has started
      req.is_cancel = 1'b0; req.token = 99; req.side = 1'b1; req.shares = 100;
      req.price = 2_120_100; req_valid = 1'b1;
      @(negedge clk);
      req_valid = 1'b0;
      repeat (100) @(negedge clk);
      check("telemetry then order: two frames", sof_cycles.size() - n0, 2);
      if (sof_cycles.size() >= n0 + 2)
        check("order right behind telemetry (/S/ to /S/ cycles)", sof_cycles[n0 + 1] - sof_cycles[n0], 15);
      if (tx_frames.size() >= nf0 + 2) begin
        check("first is telemetry", get_be(tx_frames[nf0], 42, 1), 8'h54);
        check("then the order", get_be(tx_frames[nf0 + 1], 43, 4), 99);
      end
    end

    check("loopback MAC faults", lmac_faults, 0);
    check("tx underruns", underruns, 0);
    check("fifo never overflowed", u_cdc.u_fifo.overflow, 0);

    if (fails == 0) begin
      $display("PASS tb_sfp2_link: %0d checks", checks);
      $finish;
    end else begin
      $display("FAIL tb_sfp2_link: %0d of %0d checks failed", fails, checks);
      $fatal(1);
    end
  end

endmodule
/* verilator lint_on PROCASSINIT */
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on WIDTHTRUNC */
/* verilator lint_on WIDTHEXPAND */
/* verilator lint_on BLKSEQ */
