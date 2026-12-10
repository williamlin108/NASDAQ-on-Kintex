`timescale 1ns / 1ps
/*
 * tb_frontend: XGMII frames through eth_rx_mac -> udp_mold_parser -> msg_fifo -> tracker_core.
 *
 * The testbench builds Ethernet / IPv4 (0x45, protocol 17) / UDP (dst port 12345) /
 * MoldUDP64 frames carrying ITCH messages, appends the IEEE 802.3 FCS (CRC-32 computed by a
 * tb function), and drives them as 64-bit XGMII words (/S/ in lane 0 or lane 4, preamble,
 * SFD, payload, FCS, /T/, idles). The front end's fault requests go to tracker_core's
 * ext_fault_req (eth_rx_mac first when both fire in the same cycle).
 *
 * Frames (sequence numbers continue, count matches the messages in the frame):
 *   1. seq 1: S 'O'
 *   2. seq 2: R for our symbol (locate 13) and an R for another symbol (locate 7)
 *   3. seq 4: four adds in one frame (two bids, two asks) plus an add on locate 7
 *   4. seq 9: lane-4 start: X on one bid and a better bid add
 *   5. seq 11: a heartbeat (count 0)
 *   6. seq 11: one add on the bid
 *   7. seq 50: an add after a sequence gap -> FC_SEQ_GAP through ext_fault_req
 * Checks: locate latched (itch_parser and udp_mold_parser's pre-filter agree), best bid/ask
 * price and shares after each step, every message of our stock reached the tracker and the
 * locate-7 add was dropped by the pre-filter, no fault until the gap, then FC_SEQ_GAP latched and the book frozen.
 * Trading is disabled (trade_enable = 0); the order path is covered by tb_tracker_system.
 */

// Testbench-only behavioural code: the stimulus and monitor processes use blocking
// assignments on tb queues and counters, which start at declaration values.
/* verilator lint_off BLKSEQ */
/* verilator lint_off PROCASSINIT */
module tb_frontend;
  import tracker_pkg::*;

  localparam logic [63:0] SYMBOL     = "QQQ     ";
  localparam logic [31:0] OPEN_PRICE = 32'd2_070_000;
  localparam logic [15:0] LOC        = 16'd13;
  localparam logic [15:0] OTHER_LOC  = 16'd7;
  localparam int          MIN_IDLES  = 64;
  int                     idle_syms  = MIN_IDLES;  // idle bytes before each frame
  localparam int          B0         = 505;  // best bid level index
  localparam longint      MAX_CYCLES = 64'd200_000;

  typedef byte unsigned bytes_t[$];

  logic clk = 1'b0;
  logic rst = 1'b1;

  logic [63:0] xgmii_rxd = {8{8'h07}};
  logic [7:0]  xgmii_rxc = 8'hFF;

  logic [63:0] mac_tdata, mold_tdata;
  logic [7:0]  mac_tkeep, mold_tkeep;
  logic        mac_tlast, mac_tvalid, mac_tready;
  logic        mold_tlast, mold_tvalid, mold_tready;
  logic [63:0] fifo_tdata;
  logic [7:0]  fifo_tkeep;
  logic        fifo_tlast, fifo_tvalid, fifo_tready;
  logic        mac_fault_req, mold_fault_req, ext_fault_req;
  fault_code_e mac_fault_code, mold_fault_code, ext_fault_code;

  order_req_t  req;
  logic        req_valid;
  ouch_evt_t   evt;
  log_rec_t    log_rec;
  logic        log_valid;
  logic        fault;
  fault_code_e fault_code;
  logic               dbg_bid_valid, dbg_ask_valid;
  logic [31:0]        dbg_bid_price, dbg_ask_price;
  logic [31:0]        dbg_shares_before, dbg_shares_after, dbg_position, dbg_last;
  logic [2:0]         dbg_state;
  logic signed [32:0] dbg_deriv;

  always #5 clk = ~clk;

  assign evt            = '0;
  assign ext_fault_req  = mac_fault_req | mold_fault_req;
  assign ext_fault_code = mac_fault_req ? mac_fault_code : mold_fault_code;

  eth_rx_mac u_mac (
      .clk, .rst, .xgmii_rxd, .xgmii_rxc,
      .m_tdata(mac_tdata), .m_tkeep(mac_tkeep), .m_tlast(mac_tlast), .m_tvalid(mac_tvalid),
      .m_tready(mac_tready), .fault_req(mac_fault_req), .fault_code(mac_fault_code)
  );

  udp_mold_parser #(.SYMBOL(SYMBOL)) u_mold (
      .clk, .rst,
      .s_tdata(mac_tdata), .s_tkeep(mac_tkeep), .s_tlast(mac_tlast), .s_tvalid(mac_tvalid),
      .s_tready(mac_tready),
      .m_tdata(mold_tdata), .m_tkeep(mold_tkeep), .m_tlast(mold_tlast), .m_tvalid(mold_tvalid),
      .m_tready(mold_tready), .fault_req(mold_fault_req), .fault_code(mold_fault_code)
  );

  msg_fifo u_fifo (
      .clk, .rst,
      .s_tdata(mold_tdata), .s_tkeep(mold_tkeep), .s_tlast(mold_tlast), .s_tvalid(mold_tvalid),
      .s_tready(mold_tready),
      .m_tdata(fifo_tdata), .m_tkeep(fifo_tkeep), .m_tlast(fifo_tlast), .m_tvalid(fifo_tvalid),
      .m_tready(fifo_tready)
  );

  tracker_core #(
      .SYMBOL    (SYMBOL),
      .OPEN_PRICE(OPEN_PRICE)
  ) u_core (
      .clk, .rst,
      .s_tdata(fifo_tdata), .s_tkeep(fifo_tkeep), .s_tlast(fifo_tlast), .s_tvalid(fifo_tvalid),
      .s_tready(fifo_tready),
      .ext_fault_req, .ext_fault_code, .trade_enable(1'b0),
      .req, .req_valid, .evt, .evt_valid(1'b0), .log_rec, .log_valid, .fault, .fault_code,
      .dbg_bid_valid, .dbg_bid_price, .dbg_ask_valid, .dbg_ask_price, .dbg_shares_before,
      .dbg_shares_after, .dbg_state, .dbg_position, .dbg_last, .dbg_deriv
  );

  // ---------------------------------------------------------------------------
  // Checks and monitors
  // ---------------------------------------------------------------------------
  int     n_checks = 0;
  int     n_fail = 0;
  int     n_msgs = 0;      // messages accepted by tracker_core's itch_parser (tlast beats)
  int     n_logs = 0;
  int     n_req = 0;
  int     fifo_peak = 0;   // most beats msg_fifo held (RAM + output queue)
  int     n_recentres = 0; // rising edges of the tracker's hold
  bit     hold_q;
  longint cycles = 0;
  logic [47:0] ts_now = 48'd34_000_000_000_000;
  byte unsigned sym_d[$];
  bit           sym_c[$];

  // Counts one check and reports a failure.
  task automatic check(input bit ok, input string what);
    n_checks++;
    if (!ok) begin
      n_fail++;
      $display("FAIL [%0t] %s", $time, what);
    end
  endtask

  // Checks a 32-bit value.
  task automatic check_eq(input logic [31:0] got, input logic [31:0] exp, input string what);
    check(got == exp, $sformatf("%s: got %0d expected %0d", what, got, exp));
  endtask

  // Counts messages into the tracker, spread log records and order requests; timeout guard.
  always @(posedge clk) begin
    cycles++;
    if (cycles > MAX_CYCLES) $fatal(1, "FAIL tb_frontend: timeout after %0d cycles", cycles);
    if (!rst && fifo_tvalid && fifo_tready && fifo_tlast) n_msgs++;
    if (!rst && u_core.hm_hold && !hold_q) n_recentres++;
    hold_q <= u_core.hm_hold;
    if (!rst && 32'(u_fifo.ram_n) + 32'(u_fifo.oq_n) > fifo_peak)
      fifo_peak = 32'(u_fifo.ram_n) + 32'(u_fifo.oq_n);
    if (!rst && log_valid) n_logs++;
    if (!rst && req_valid) n_req++;
  end

  // ---------------------------------------------------------------------------
  // ITCH, MoldUDP64 and XGMII builders
  // ---------------------------------------------------------------------------

  // Appends v as n big-endian bytes.
  function automatic void put(inout bytes_t b, input logic [63:0] v, input int n);
    for (int i = n - 1; i >= 0; i--) b.push_back(v[8*i +: 8]);
  endfunction

  // ITCH header: type, locate, tracking 0, the current timestamp.
  function automatic bytes_t hdr(input byte unsigned t, input logic [15:0] loc);
    bytes_t b;
    b.push_back(t);
    put(b, 64'(loc), 2);
    put(b, 64'd0, 2);
    put(b, 64'(ts_now), 6);
    return b;
  endfunction

  // Price of level i (whole cents above OPEN_PRICE).
  function automatic logic [31:0] px(input int i);
    return OPEN_PRICE + 32'(i) * 32'd100;
  endfunction

  // S (system event).
  function automatic bytes_t m_s(input byte unsigned code);
    bytes_t b;
    b = hdr("S", 16'd0);
    b.push_back(code);
    return b;
  endfunction

  // R (stock directory, 39 bytes).
  function automatic bytes_t m_r(input logic [15:0] loc, input logic [63:0] sym);
    bytes_t b;
    b = hdr("R", loc);
    put(b, sym, 8);
    repeat (20) b.push_back(8'd0);
    return b;
  endfunction

  // A (add order, 36 bytes).
  function automatic bytes_t m_a(input logic [15:0] loc, input logic [63:0] r, input bit buy,
                                 input logic [31:0] shares, input logic [31:0] price);
    bytes_t b;
    b = hdr("A", loc);
    put(b, r, 8);
    b.push_back(buy ? "B" : "S");
    put(b, 64'(shares), 4);
    put(b, SYMBOL, 8);
    put(b, 64'(price), 4);
    return b;
  endfunction

  // X (order cancel, 23 bytes).
  function automatic bytes_t m_x(input logic [63:0] r, input logic [31:0] shares);
    bytes_t b;
    b = hdr("X", LOC);
    put(b, r, 8);
    put(b, 64'(shares), 4);
    return b;
  endfunction

  // Builds an Ethernet/IPv4/UDP/MoldUDP64 frame (without FCS) around the messages.
  function automatic bytes_t make_frame(input logic [63:0] seq, input bytes_t msgs[$]);
    bytes_t f;
    put(f, 64'h0200_0000_0001, 6);         // destination MAC
    put(f, 64'h0200_0000_0002, 6);         // source MAC
    put(f, 64'h0800, 2);                   // EtherType IPv4
    f.push_back(8'h45);                    // version 4, IHL 5
    f.push_back(8'h00);                    // DSCP
    put(f, 64'd0, 2);                      // total length (not checked)
    put(f, 64'h1234, 2);                   // id
    put(f, 64'h4000, 2);                   // flags: don't fragment
    f.push_back(8'd64);                    // TTL
    f.push_back(8'd17);                    // UDP
    put(f, 64'd0, 2);                      // header checksum (not checked)
    put(f, 64'hC0A8_0001, 4);              // source IP
    put(f, 64'hE000_0001, 4);              // destination IP (multicast)
    put(f, 64'd5000, 2);                   // UDP source port
    put(f, 64'd12345, 2);                  // UDP destination port
    put(f, 64'd0, 2);                      // UDP length (not checked)
    put(f, 64'd0, 2);                      // UDP checksum
    repeat (10) f.push_back("S");          // MoldUDP64 session
    put(f, seq, 8);
    put(f, 64'(msgs.size()), 2);
    foreach (msgs[j]) begin
      put(f, 64'(msgs[j].size()), 2);
      foreach (msgs[j][k]) f.push_back(msgs[j][k]);
    end
    return f;
  endfunction

  // Returns the IEEE 802.3 FCS (complemented reflected CRC-32) of a byte list.
  function automatic logic [31:0] fcs32(input bytes_t b);
    logic [31:0] c;
    c = 32'hFFFF_FFFF;
    foreach (b[j])
      for (int i = 0; i < 8; i++) c = {1'b0, c[31:1]} ^ ({32{c[0] ^ b[j][i]}} & 32'hEDB8_8320);
    return ~c;
  endfunction

  // Appends one XGMII lane symbol.
  task automatic push_sym(input byte unsigned d, input bit c);
    sym_d.push_back(d);
    sym_c.push_back(c);
  endtask

  // Appends a frame as XGMII symbols: idles, /S/ in the given lane, preamble, SFD, FCS, /T/.
  task automatic push_frame(input bytes_t f, input int lane);
    logic [31:0] fcs;
    fcs = fcs32(f);
    repeat (idle_syms) push_sym(8'h07, 1'b1);
    while ((sym_d.size() & 7) != lane) push_sym(8'h07, 1'b1);
    push_sym(8'hFB, 1'b1);
    repeat (6) push_sym(8'h55, 1'b0);
    push_sym(8'hD5, 1'b0);
    foreach (f[i]) push_sym(f[i], 1'b0);
    for (int i = 0; i < 4; i++) push_sym(fcs[8*i +: 8], 1'b0);
    push_sym(8'hFD, 1'b1);
  endtask

  // Drives all queued symbols, 8 per cycle (idle-padded), then idles for a while.
  task automatic drive_all();
    while (sym_d.size() > 0) begin
      @(negedge clk);
      for (int j = 0; j < 8; j++) begin
        if (sym_d.size() > 0) begin
          xgmii_rxd[8*j +: 8] = sym_d.pop_front();
          xgmii_rxc[j]        = sym_c.pop_front();
        end else begin
          xgmii_rxd[8*j +: 8] = 8'h07;
          xgmii_rxc[j]        = 1'b1;
        end
      end
    end
    @(negedge clk);
    xgmii_rxd = {8{8'h07}};
    xgmii_rxc = 8'hFF;
    repeat (200) @(negedge clk);
  endtask

  // Sends n frames of 12 messages from sequence number seq0 back to back at the minimum gap.
  task automatic stress_packed(input logic [63:0] seq0, input int n);
    bytes_t m[$];
    idle_syms = 12;
    for (int f = 0; f < n; f++) begin
      m = {};
      for (int k = 0; k < 6; k++) begin
        bit buy = (k % 2 == 0);
        // the touch jumps far every 4th frame (a window re-centre), otherwise stays put
        int base = 100 + ((f / 4) * 173) % 700;
        int lvl = buy ? base + k / 2 : base + 10 + k / 2;
        int r = 5000 + f * 6 + k;
        m.push_back(m_a(LOC, 64'(r), buy, 32'd100, px(lvl)));
      end
      if (f == 0) begin
        // empty the book left by steps 1-6, so each frame's adds set the touch
        m.push_back(m_x(64'd101, 32'd60));
        m.push_back(m_x(64'd102, 32'd200));
        m.push_back(m_x(64'd103, 32'd70));
        m.push_back(m_x(64'd104, 32'd30));
        m.push_back(m_x(64'd201, 32'd300));
        m.push_back(m_x(64'd202, 32'd50));
      end else begin
        for (int k = 0; k < 6; k++) begin
          int r = 5000 + (f - 1) * 6 + k;
          m.push_back(m_x(64'(r), 32'd100));
        end
      end
      push_frame(make_frame(seq0 + 64'(f * 12), m), 0);
      ts_now = ts_now + 48'd10;
    end
    drive_all();
    // the FIFO may still hold a backlog: let it drain before the checks
    while (fifo_tvalid) @(negedge clk);
    repeat (200) @(negedge clk);
    idle_syms = MIN_IDLES;
  endtask

  // Sends one frame of messages starting in the given lane and lets it settle.
  task automatic send(input logic [63:0] seq, input bytes_t msgs[$], input int lane);
    push_frame(make_frame(seq, msgs), lane);
    drive_all();
    ts_now = ts_now + 48'd1000;
  endtask

  // ---------------------------------------------------------------------------
  // Main
  // ---------------------------------------------------------------------------
  initial begin
    bytes_t m[$];
    repeat (10) @(negedge clk);
    rst = 1'b0;
    // Wait for the hashmap and level_book clear sweeps after rst.
    wait (u_core.msg_ready && !u_core.hm_hold);
    repeat (20) @(negedge clk);

    // 1. S 'O'.
    m = {};
    m.push_back(m_s("O"));
    send(64'd1, m, 0);
    check_eq(n_msgs, 1, "frame 1: one message delivered");
    check(!u_core.locate_valid, "no locate before R");

    // 2. Two R messages in one frame; only ours latches.
    m = {};
    m.push_back(m_r(OTHER_LOC, "ZZZZ    "));
    m.push_back(m_r(LOC, SYMBOL));
    send(64'd2, m, 0);
    check_eq(n_msgs, 3, "frame 2: two messages delivered");
    check(u_core.locate_valid, "locate latched");
    check_eq(32'(u_core.our_locate), 32'(LOC), "our locate");
    check(u_mold.pf_valid, "pre-filter learnt the locate");
    check_eq(32'(u_mold.pf_locate), 32'(LOC), "pre-filter locate = itch_parser locate");

    // 3. Five adds in one frame (one on another locate).
    m = {};
    m.push_back(m_a(LOC, 64'd101, 1'b1, 32'd100, px(B0)));
    m.push_back(m_a(LOC, 64'd102, 1'b1, 32'd200, px(B0 - 1)));
    m.push_back(m_a(OTHER_LOC, 64'd900, 1'b1, 32'd999, px(B0 + 1)));
    m.push_back(m_a(LOC, 64'd201, 1'b0, 32'd300, px(B0 + 2)));
    m.push_back(m_a(LOC, 64'd202, 1'b0, 32'd50, px(B0 + 2)));
    send(64'd4, m, 0);
    // The other stock's add is dropped by udp_mold_parser's pre-filter: 4 of 5 delivered.
    check_eq(n_msgs, 7, "frame 3: four of five messages delivered");
    check(dbg_bid_valid && dbg_ask_valid, "both sides valid");
    check_eq(dbg_bid_price, px(B0), "frame 3: best bid price");
    check_eq(32'(u_core.bid_shares), 100, "frame 3: best bid shares");
    check_eq(dbg_ask_price, px(B0 + 2), "frame 3: best ask price");
    check_eq(32'(u_core.ask_shares), 350, "frame 3: best ask shares");

    // 4. Lane-4 start: a partial cancel and a better bid.
    m = {};
    m.push_back(m_x(64'd101, 32'd40));
    m.push_back(m_a(LOC, 64'd103, 1'b1, 32'd70, px(B0 + 1)));
    send(64'd9, m, 4);
    check_eq(n_msgs, 9, "frame 4: two messages delivered");
    check_eq(dbg_bid_price, px(B0 + 1), "frame 4: better bid");
    check_eq(32'(u_core.bid_shares), 70, "frame 4: best bid shares");

    // 5. Heartbeat (count 0) keeps the sequence; 6. one more add.
    m = {};
    send(64'd11, m, 4);
    check_eq(n_msgs, 9, "heartbeat delivers nothing");
    m = {};
    m.push_back(m_a(LOC, 64'd104, 1'b1, 32'd30, px(B0 + 1)));
    send(64'd11, m, 0);
    check_eq(n_msgs, 10, "frame 6: one message delivered");
    check_eq(32'(u_core.bid_shares), 100, "frame 6: best bid shares");
    check(!fault, $sformatf("no fault before the gap (%s)", fault_code.name()));
    check(n_logs > 0, "spread log records produced");
    check_eq(n_req, 0, "no orders with trading disabled");

    // 6b. Packed frames back to back at the minimum gap (as itch-replay sends them): 12 of
    //     our messages each, adds and cancels of the previous frame's adds. Every 4th frame
    //     the touch jumps far, so the level window re-centres (the tracker holds ~70 cycles
    //     while a frame takes ~55). msg_fifo absorbs the stalls: no FC_OVERRUN, every
    //     message delivered. (Without the FIFO this overruns.)
    stress_packed(64'd12, 40);
    check(!fault, $sformatf("no fault after packed frames (%s)", fault_code.name()));
    check_eq(n_msgs, 10 + 40 * 12, "packed frames: every message delivered");
    check(fifo_peak > 2, $sformatf("tracker stalls reached the FIFO's RAM (peak %0d)", fifo_peak));
    check(n_recentres >= 8, $sformatf("the window re-centred (%0d holds)", n_recentres));

    // 7. Sequence gap: FC_SEQ_GAP reaches the tracker's fault latch.
    m = {};
    m.push_back(m_a(LOC, 64'd105, 1'b1, 32'd500, px(B0 + 1)));
    send(64'd50, m, 0);
    check(fault, "sequence gap latched a fault");
    check(fault_code == FC_SEQ_GAP, $sformatf("fault code is FC_SEQ_GAP (got %s)",
                                              fault_code.name()));

    if (n_fail == 0) $display("PASS tb_frontend: %0d checks", n_checks);
    else begin
      $display("FAIL tb_frontend: %0d of %0d checks failed", n_fail, n_checks);
      $fatal(1);
    end
    $finish;
  end

  // Unused DUT outputs (order and debug ports), kept for the full port list.
  logic unused_ok;
  assign unused_ok = ^{req, log_rec, dbg_shares_before, dbg_shares_after, dbg_state,
                       dbg_position, dbg_last, dbg_deriv};

endmodule
/* verilator lint_on PROCASSINIT */
/* verilator lint_on BLKSEQ */
