`timescale 1ns / 1ps
/*
 * tb_tracker_system: system test of tracker_core with the replay and the OUCH model.
 *
 * Part 1, directed synthetic day (messages built here, fed from the replay's queue):
 *   R latch (an R for another symbol and messages of another locate are ignored), book
 *   build on both sides, volume so last > 0, Q 'O' opens the window, a buy claimed
 *   ack-first, orders ahead cancelling/executing so before falls and an order behind
 *   adding to after, our fill -> LONG -> sell claimed add-first -> through-price fill ->
 *   IDLE, then a buy cancelled because the bid moved above it and a buy cancelled by
 *   trade_enable going low. before/after/position/state are checked at each step.
 *
 * Part 2, real-data replay of tb/data/20191230_QQQ.itch (NASDAQ BX ITCH 5.0, 2019-12-30,
 * QQQ plus all S messages). Testbench choices, documented here:
 *   - BX has no Nasdaq opening cross, so the file has no Q 'O'. A synthetic Q 'O' for our
 *     locate is injected before the first record with ts >= +open_ts. Default 11:30:00
 *     (41400000000000 ns): BX's thin QQQ book has 117 messages with a spread > 31 ticks or
 *     an empty side between 09:41:56 and 11:19:22, which the fixed 32-tick window cannot
 *     hold (FC_EMPTY_SIDE); none after that. +open_ts=34200000000000 +expect_fault runs
 *     from 09:30 (measured: FC_EMPTY_SIDE raised at message ts 34328388060191, 09:32:08).
 *   - OPEN_PRICE = $207.00 (same as main.sv): QQQ adds (0.1-99.9 pct) span $211.20-$213.69
 *     and executions $211.19-$213.62, so the 1024-tick ($10.24) table holds the day.
 *   - INTERVAL_SHIFT = 34 (one interval = 17.2 s) and FILL_K = 2: BX trades QQQ only every
 *     few seconds, so with the handoff's 1 ms interval last is almost always 0 and nothing
 *     would ever trade. With these values last > 0 for most of the day and the best bid
 *     queue is short enough (< 2 * last) some of the time, so the strategy trades sometimes.
 *   It must end with no fault; otherwise the fault code is reported. Measured default run:
 *   450502 records, 3241 orders, 883 fills, 2358 cancels, no fault; it ends LONG 100
 *   because the day's last fills leave a sell resting that never executes.
 *   Other data: -GSYMBOL='"AAPL    "' -GOPEN_PRICE=2840000 with +itch=<AAPL file>
 *   +open_ts=34200000000000 +expect_fault reports FC_EMPTY_SIDE at the open (BX's AAPL
 *   book is one-sided at 09:30).
 *
 * Plusargs: +itch=<file> (default tb/data/20191230_QQQ.itch, run from GeminiImpl/),
 * +open_ts=<ns>, +csv1=<file>, +csv2=<file> (spread logs, default /tmp/gem_spread_*.csv),
 * +skip_real (part 1 only), +expect_fault (part 2 reports a fault instead of failing).
 */

// Testbench-only behavioural code: the monitor and stimulus processes use blocking
// assignments on tb counters, and the clock and counters start at declaration values.
/* verilator lint_off BLKSEQ */
/* verilator lint_off PROCASSINIT */
module tb_tracker_system #(
    // Overridable for other data files, e.g. -GSYMBOL='"AAPL    "' -GOPEN_PRICE=2840000.
    parameter logic [63:0] SYMBOL         = "QQQ     ",
    parameter logic [31:0] OPEN_PRICE     = 32'd2_070_000,
    parameter int          INTERVAL_SHIFT = 34,
    parameter logic [31:0] FILL_K         = 2
);
  import tracker_pkg::*;

  localparam int          MAXB           = 64;
  localparam logic [15:0] LOC            = 16'd13;   // our locate in part 1
  localparam logic [15:0] OTHER_LOC      = 16'd7;
  localparam longint      MAX_CYCLES     = 64'd60_000_000;

  typedef byte unsigned bytes_t[$];

  // ---------------------------------------------------------------------------
  // DUT, replay and OUCH model
  // ---------------------------------------------------------------------------
  logic clk = 1'b0;
  logic rst = 1'b1;
  logic trade_enable = 1'b1;
  logic ack_first = 1'b1;

  logic [63:0] s_tdata;
  logic [7:0]  s_tkeep;
  logic        s_tlast, s_tvalid, s_tready;
  order_req_t  req;
  logic        req_valid;
  ouch_evt_t   evt;
  logic        evt_valid;
  log_rec_t    log_rec;
  logic        log_valid;
  logic        fault;
  fault_code_e fault_code;
  logic               dbg_bid_valid, dbg_ask_valid;
  logic [31:0]        dbg_bid_price, dbg_ask_price;
  logic [31:0]        dbg_shares_before, dbg_shares_after, dbg_position, dbg_last;
  logic [2:0]         dbg_state;
  logic signed [32:0] dbg_deriv;

  logic              obs_valid, inj_valid, inj_take, hold_file, idle;
  logic [8*MAXB-1:0] obs_msg, inj_msg;
  int                obs_len, inj_len, inj_done, rec_done;
  int                n_accepted, n_executed, n_canceled, shares_filled;

  always #5 clk = ~clk;

  tracker_core #(
      .SYMBOL        (SYMBOL),
      .OPEN_PRICE    (OPEN_PRICE),
      .INTERVAL_SHIFT(INTERVAL_SHIFT),
      .FILL_K        (FILL_K)
  ) u_core (
      .clk, .rst, .s_tdata, .s_tkeep, .s_tlast, .s_tvalid, .s_tready,
      .ext_fault_req(1'b0), .ext_fault_code(FC_NONE), .trade_enable,
      .req, .req_valid, .evt, .evt_valid, .log_rec, .log_valid, .fault, .fault_code,
      .dbg_bid_valid, .dbg_bid_price, .dbg_ask_valid, .dbg_ask_price, .dbg_shares_before,
      .dbg_shares_after, .dbg_state, .dbg_position, .dbg_last, .dbg_deriv
  );

  tb_replay #(.MAXB(MAXB)) u_replay (
      .clk, .rst, .m_tdata(s_tdata), .m_tkeep(s_tkeep), .m_tlast(s_tlast),
      .m_tvalid(s_tvalid), .m_tready(s_tready), .obs_valid, .obs_msg, .obs_len,
      .inj_valid, .inj_msg, .inj_len, .inj_take, .inj_done, .hold_file, .log_rec, .log_valid,
      .rec_done, .idle
  );

  tb_ouch_model #(.MAXB(MAXB), .SYMBOL(SYMBOL)) u_ouch (
      .clk, .rst, .req, .req_valid, .evt, .evt_valid, .obs_valid, .obs_msg, .obs_len,
      .inj_valid, .inj_msg, .inj_len, .inj_take, .inj_done, .rec_done, .hold_file, .ack_first,
      .n_accepted, .n_executed, .n_canceled, .shares_filled
  );

  // ---------------------------------------------------------------------------
  // Checks and monitors
  // ---------------------------------------------------------------------------
  int     n_checks = 0;
  int     n_fail = 0;
  int     n_enter = 0;
  int     n_cancel_req = 0;
  longint cycles = 0;
  logic [47:0] ts_now = '0;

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

  // Counts order requests and guards against a hung simulation.
  always @(posedge clk) begin
    cycles++;
    if (cycles > MAX_CYCLES) $fatal(1, "FAIL tb_tracker_system: timeout after %0d cycles", cycles);
    if (cycles % 64'd5_000_000 == 0)
      $display("[progress] cycle %0d: records %0d, ts %0d, hold_file %0b, tvalid %0b tready %0b, state %0d, fault %0b",
               cycles, rec_done, u_core.last_ts, hold_file, s_tvalid, s_tready, dbg_state, fault);
    if (req_valid && !rst) begin
      if (req.is_cancel) n_cancel_req++;
      else n_enter++;
    end
  end

  logic        fault_q = 1'b0;
  logic [47:0] fault_ts = '0;

  // Reports the first fault as it happens and remembers the message ts it came with.
  always @(posedge clk) begin
    fault_q <= fault;
    if (!rst && fault && !fault_q) begin
      fault_ts <= u_core.last_ts;
      $display("[%0t] FAULT raised: %s (code %0d) at message ts %0d", $time, fault_code.name(),
               fault_code, u_core.last_ts);
    end
  end

  // ---------------------------------------------------------------------------
  // ITCH message builders (big-endian fields)
  // ---------------------------------------------------------------------------

  // Appends v as n big-endian bytes.
  function automatic void put(inout bytes_t b, input logic [63:0] v, input int n);
    for (int i = n - 1; i >= 0; i--) b.push_back(v[8*i +: 8]);
  endfunction

  // Header: type, locate, tracking 0, the current directed timestamp.
  function automatic bytes_t hdr(input byte unsigned t, input logic [15:0] loc);
    bytes_t b;
    b.push_back(t);
    put(b, 64'(loc), 2);
    put(b, 64'd0, 2);
    put(b, 64'(ts_now), 6);
    return b;
  endfunction

  // Price of directed level i (whole cents above OPEN_PRICE).
  function automatic logic [31:0] px(input int i);
    return OPEN_PRICE + 32'(i) * 32'd100;
  endfunction

  // S (system event) with the given event code.
  function automatic bytes_t m_s(input byte unsigned code);
    bytes_t b = hdr("S", 16'd0);
    b.push_back(code);
    return b;
  endfunction

  // R (stock directory) binding loc to sym.
  function automatic bytes_t m_r(input logic [15:0] loc, input logic [63:0] sym);
    bytes_t b = hdr("R", loc);
    put(b, sym, 8);
    repeat (20) b.push_back(8'd0);  // the rest of the 39-byte stock directory
    return b;
  endfunction

  // A (add order, no MPID) for SYMBOL.
  function automatic bytes_t m_a(input logic [15:0] loc, input logic [63:0] r, input bit buy,
                                 input logic [31:0] shares, input logic [31:0] price);
    bytes_t b = hdr("A", loc);
    put(b, r, 8);
    b.push_back(buy ? "B" : "S");
    put(b, 64'(shares), 4);
    put(b, SYMBOL, 8);
    put(b, 64'(price), 4);
    return b;
  endfunction

  // E (order executed) on our locate.
  function automatic bytes_t m_e(input logic [63:0] r, input logic [31:0] shares);
    bytes_t b = hdr("E", LOC);
    put(b, r, 8);
    put(b, 64'(shares), 4);
    put(b, 64'd0, 8);
    return b;
  endfunction

  // X (order cancel, partial) on our locate.
  function automatic bytes_t m_x(input logic [63:0] r, input logic [31:0] shares);
    bytes_t b = hdr("X", LOC);
    put(b, r, 8);
    put(b, 64'(shares), 4);
    return b;
  endfunction

  // D (order delete) on our locate.
  function automatic bytes_t m_d(input logic [63:0] r);
    bytes_t b = hdr("D", LOC);
    put(b, r, 8);
    return b;
  endfunction

  // Q (cross trade, 40 bytes): shares, stock, cross price, match number, cross type.
  function automatic bytes_t m_q(input logic [15:0] loc, input byte unsigned ctype);
    bytes_t b = hdr("Q", loc);
    put(b, 64'd0, 8);
    put(b, SYMBOL, 8);
    put(b, 64'd0, 4);
    put(b, 64'd0, 8);
    b.push_back(ctype);
    return b;
  endfunction

  // Queues a directed message and advances the directed clock by 1 us.
  task automatic send(input bytes_t b);
    u_replay.push_record(b);
    ts_now = ts_now + 48'd1000;
  endtask

  // Waits until the replay and the model have been quiet for a while.
  task automatic settle();
    int quiet = 0;
    while (quiet < 300) begin
      @(negedge clk);
      if (idle && !hold_file && !req_valid && !evt_valid) quiet++;
      else quiet = 0;
    end
  endtask

  // ---------------------------------------------------------------------------
  // Part 1: directed synthetic day
  // ---------------------------------------------------------------------------
  localparam int B0 = 505;  // best bid level index; best ask is B0 + 2

  // Runs the directed day and its checks.
  task automatic part1();
    int csv_rows;
    string csv;
    if (!$value$plusargs("csv1=%s", csv)) csv = "/tmp/gem_spread_directed.csv";
    u_replay.open_csv(csv);
    ack_first = 1'b1;
    ts_now = 48'(64'd2000 << INTERVAL_SHIFT);

    // Pre-open: locate latch with distractors, book build, volume.
    send(m_s("O"));
    send(m_a(OTHER_LOC, 64'd900, 1'b1, 32'd1000, px(B0)));  // no locate yet, other stock
    send(m_r(OTHER_LOC, "ZZZZ    "));
    send(m_a(LOC, 64'd99, 1'b1, 32'd999, px(B0)));         // before our R: dropped
    send(m_r(LOC, SYMBOL));
    send(m_s("S"));
    send(m_a(OTHER_LOC, 64'd901, 1'b1, 32'd1000, px(B0)));  // other locate: dropped
    send(m_a(LOC, 64'd101, 1'b1, 32'd100, px(B0)));
    send(m_a(LOC, 64'd102, 1'b1, 32'd100, px(B0)));
    send(m_a(LOC, 64'd103, 1'b1, 32'd300, px(B0 - 1)));
    send(m_a(LOC, 64'd104, 1'b1, 32'd500, px(B0 - 2)));
    send(m_a(LOC, 64'd201, 1'b0, 32'd100, px(B0 + 2)));
    send(m_a(LOC, 64'd202, 1'b0, 32'd50,  px(B0 + 2)));
    send(m_a(LOC, 64'd203, 1'b0, 32'd400, px(B0 + 3)));
    send(m_a(LOC, 64'd204, 1'b0, 32'd400, px(B0 + 4)));
    send(m_a(LOC, 64'd205, 1'b0, 32'd300, px(B0 + 5)));
    send(m_e(64'd205, 32'd300));                           // 300 shares of volume
    settle();
    check(u_core.locate_valid && u_core.our_locate == LOC, "R latched our locate");
    check(dbg_bid_valid && dbg_ask_valid, "both sides valid");
    check_eq(dbg_bid_price, px(B0), "best bid price");
    check_eq(32'(u_core.bid_shares), 200, "best bid shares (other-locate adds ignored)");
    check_eq(dbg_ask_price, px(B0 + 2), "best ask price");
    check_eq(32'(u_core.ask_shares), 150, "best ask shares");
    check_eq(32'(dbg_state), 0, "IDLE before the window opens");
    check_eq(n_enter, 0, "no order before the window opens");
    check(!u_core.trade_window, "window closed before Q 'O'");

    // Q 'O' in the next interval: last = 300, so 200 < FILL_K*300 and we buy at the bid.
    ts_now = 48'(64'd2001 << INTERVAL_SHIFT);
    send(m_q(LOC, "O"));
    settle();
    check(u_core.trade_window, "Q 'O' opened the window");
    check_eq(dbg_last, 300, "last = previous interval volume");
    check_eq(n_enter, 1, "one buy sent");
    check_eq(32'(dbg_state), 1, "BUY_WORKING");
    check(u_core.claimed, "buy claimed (ack first)");
    check_eq(dbg_shares_before, 200, "before = level at our price");
    check_eq(dbg_shares_after, 0, "after = 0");
    check_eq(u_core.our_remaining, 100, "our remaining");
    check_eq(dbg_bid_price, px(B0), "we joined the best bid");

    // An order behind us adds; orders ahead cancel and execute.
    send(m_a(LOC, 64'd106, 1'b1, 32'd150, px(B0)));
    send(m_x(64'd101, 32'd40));
    settle();
    check_eq(dbg_shares_after, 150, "after += add behind us");
    check_eq(dbg_shares_before, 160, "before -= X ahead");
    send(m_d(64'd102));
    settle();
    check_eq(dbg_shares_before, 60, "before -= D ahead");
    send(m_e(64'd101, 32'd60));
    settle();
    check_eq(dbg_shares_before, 0, "before -= E ahead");
    check_eq(32'(dbg_state), 1, "still BUY_WORKING");

    // An execution behind us means we were filled first -> LONG -> sell at the best ask
    // (the sell is claimed add-first).
    ack_first = 1'b0;
    send(m_e(64'd106, 32'd50));
    settle();
    check_eq(n_executed, 1, "buy filled");
    check_eq(dbg_position, 100, "position 100");
    check_eq(n_enter, 2, "sell sent");
    check_eq(32'(dbg_state), 4, "SELL_WORKING");
    check(u_core.claimed, "sell claimed (add first)");
    check_eq(dbg_shares_before, 150, "sell before = ask level");
    check_eq(dbg_shares_after, 0, "sell after = 0");
    check_eq(dbg_bid_price, px(B0), "bid level still has the order behind us");
    check_eq(32'(u_core.bid_shares), 100, "bid shares after our fill and E 106");

    // A big bid stops an immediate re-buy; the ask queue moves; a through-price execution
    // fills our sell -> IDLE.
    send(m_a(LOC, 64'd107, 1'b1, 32'd1000, px(B0)));
    send(m_a(LOC, 64'd206, 1'b0, 32'd200, px(B0 + 2)));
    send(m_e(64'd201, 32'd100));
    settle();
    check_eq(dbg_shares_after, 200, "sell after += add behind");
    check_eq(dbg_shares_before, 50, "sell before -= E ahead");
    send(m_e(64'd203, 32'd100));
    settle();
    check_eq(n_executed, 2, "sell filled through our price");
    check_eq(dbg_position, 0, "flat again");
    check_eq(32'(dbg_state), 0, "IDLE");
    check(!u_core.claimed, "nothing claimed");
    check_eq(n_enter, 2, "no new order while the bid queue is long");

    // The bid queue shortens -> buy; a better bid appears -> cancel; the re-buy at the new
    // bid is cancelled by trade_enable going low.
    ack_first = 1'b1;
    send(m_d(64'd107));
    settle();
    check_eq(n_enter, 3, "buy again once the bid queue is short");
    check_eq(32'(dbg_state), 1, "BUY_WORKING again");
    check_eq(dbg_shares_before, 100, "before = order 106's remaining 100");
    send(m_a(LOC, 64'd108, 1'b1, 32'd100, px(B0 + 1)));
    settle();
    check_eq(n_canceled, 1, "bid moved above us -> canceled");
    check_eq(n_enter, 4, "re-joined at the new best bid");
    check_eq(dbg_shares_before, 100, "before at the new bid");
    trade_enable = 1'b0;
    settle();
    check_eq(n_canceled, 2, "trade_enable low -> canceled");
    check_eq(n_cancel_req, 2, "exactly two cancel requests");
    check_eq(32'(dbg_state), 0, "IDLE");
    check_eq(dbg_position, 0, "flat at the end");
    check(!fault, $sformatf("no fault in the directed day (%s)", fault_code.name()));
    u_replay.close_csv(csv_rows);
    check(csv_rows > 0, "spread log written");
    $display("part 1: %0d spread log rows -> %s", csv_rows, csv);
  endtask

  // ---------------------------------------------------------------------------
  // Part 2: real-data replay
  // ---------------------------------------------------------------------------

  // Replays the recorded file and checks it finishes without a fault.
  task automatic part2();
    string  path, csv;
    longint open_ts;
    int     csv_rows;
    bit     expect_fault;
    bytes_t q;
    longint c0;
    if (!$value$plusargs("itch=%s", path)) path = "tb/data/20191230_QQQ.itch";
    if (!$value$plusargs("open_ts=%d", open_ts)) open_ts = 64'd41400000000000;
    if (!$value$plusargs("csv2=%s", csv)) csv = "/tmp/gem_spread_real.csv";
    expect_fault = $test$plusargs("expect_fault");
    $display("part 2: replaying %s, synthetic Q 'O' at ts %0d", path, open_ts);

    // Fresh start: reset the tracker and the model, enable trading.
    rst = 1'b1;
    trade_enable = 1'b1;
    ack_first = 1'b1;
    repeat (10) @(negedge clk);
    rst = 1'b0;
    c0 = cycles;
    n_enter = 0;
    n_cancel_req = 0;
    u_replay.open_csv(csv);
    u_replay.open_file(path);
    // Build the Q 'O' once our locate is known from the file's R message.
    wait (u_core.locate_valid);
    ts_now = 48'(open_ts);
    q = m_q(u_core.our_locate, "O");
    u_replay.add_timed(48'(open_ts), q);
    // Alternate the claim race between orders.
    fork
      forever begin
        @(posedge clk);
        if (evt_valid && evt.kind == OUCH_ACCEPTED) ack_first = ~ack_first;
      end
    join_none
    settle();
    u_replay.close_csv(csv_rows);
    $display("part 2: %0d records, %0d cycles, %0d spread log rows -> %s", rec_done,
             cycles - c0, csv_rows, csv);
    $display("part 2: orders %0d, cancel requests %0d, accepted %0d, executed %0d (%0d shares), canceled %0d, final position %0d, state %0d",
             n_enter, n_cancel_req, n_accepted, n_executed, shares_filled, n_canceled,
             dbg_position, dbg_state);
    $display("part 2: final last %0d, deriv %0d", dbg_last, dbg_deriv);
    if (fault)
      $display("part 2: FAULT %s (code %0d), raised at message ts %0d", fault_code.name(),
               fault_code, fault_ts);
    if (expect_fault) check(fault, "real-data replay was expected to fault");
    else check(!fault, $sformatf("real-data replay ends with no fault (got %s)", fault_code.name()));
    check(u_replay.file_eof && rec_done > 1000, "whole file replayed");
    if (!expect_fault) check(n_enter > 0, "the strategy traded on the real data");
  endtask

  // ---------------------------------------------------------------------------
  // Main
  // ---------------------------------------------------------------------------
  initial begin
    repeat (10) @(negedge clk);
    rst = 1'b0;
    part1();
    if (!$test$plusargs("skip_real")) part2();
    if (n_fail == 0) $display("PASS tb_tracker_system: %0d checks", n_checks);
    else begin
      $display("FAIL tb_tracker_system: %0d of %0d checks failed", n_fail, n_checks);
      $fatal(1);
    end
    $finish;
  end

endmodule
/* verilator lint_on PROCASSINIT */
/* verilator lint_on BLKSEQ */
