`timescale 1ns / 1ps
/*
 * tb_decision: self-checking testbench for decision.sv.
 *
 * Drives the book, queue and volume inputs directly and plays the OUCH side (Executed /
 * Canceled events). Covers the full round trip, every buy cancel rule, the sell
 * ask-moved-down rule (and that a long ask queue does not cancel a sell), partial fills,
 * fills during a cancel, last == 0, the trading window (open, halt, resume, close paths)
 * and the fault response (cancel, then block forever while holding the position).
 * Ends with "PASS tb_decision: <N> checks" or "FAIL ..." and $fatal.
 */
module tb_decision;
  import tracker_pkg::*;

  localparam logic [47:0] GUARD = 48'd57000000000000;
  localparam logic [47:0] T_DAY = 48'd36000000000000;  // 10:00, inside the window
  localparam logic [31:0] BID   = 32'd1000000;
  localparam logic [31:0] ASK   = 32'd1000100;
  localparam int          MAX_CYCLES = 20000;

  // State encoding copied from decision.sv.
  localparam logic [2:0] S_IDLE         = 3'd0;
  localparam logic [2:0] S_BUY_WORKING  = 3'd1;
  localparam logic [2:0] S_CANCEL_BUY   = 3'd2;
  localparam logic [2:0] S_LONG         = 3'd3;
  localparam logic [2:0] S_SELL_WORKING = 3'd4;
  localparam logic [2:0] S_CANCEL_SELL  = 3'd5;

  logic                 clk;
  logic                 rst;
  itch_msg_t            msg;
  logic                 msg_fire;
  logic                 trade_enable;
  logic                 fault;
  logic                 bid_valid;
  logic [31:0]          bid_price;
  logic [IDX_W-1:0]     bid_idx;
  logic [LEVEL_W-1:0]   bid_shares;
  logic                 ask_valid;
  logic [31:0]          ask_price;
  logic [IDX_W-1:0]     ask_idx;
  logic                 claimed;
  logic [31:0]          shares_before;
  logic [31:0]          last;
  logic signed [32:0]   deriv;
  ouch_evt_t            evt;
  logic                 evt_valid;
  order_req_t           req;
  logic                 req_valid;
  logic                 send_valid;
  logic                 send_side;
  logic [IDX_W-1:0]     send_idx;
  logic [31:0]          send_shares;
  logic                 trade_window;
  logic [2:0]           state;
  logic [31:0]          position;

  int         n_checks = 0;
  int         n_fail   = 0;
  int         cyc      = 0;
  int         req_count = 0;
  order_req_t last_req;
  logic [IDX_W-1:0] last_send_idx;

  decision dut (.*);

  // 100 MHz clock (period only matters relative to the #1 drive offset).
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // Records one check and reports it if it failed.
  task automatic check(input logic cond, input string what);
    n_checks++;
    if (!cond) begin
      n_fail++;
      $display("  FAIL @%0d: %s (state=%0d pos=%0d)", cyc, what, state, position);
    end
  endtask

  // Advances one clock, then captures any request and checks the send pulse matches it.
  task automatic tick();
    @(posedge clk);
    #1;
    cyc++;
    if (cyc > MAX_CYCLES) begin
      $display("FAIL tb_decision: timeout after %0d cycles", cyc);
      $fatal(1);
    end
    if (req_valid) begin
      req_count++;
      last_req      = req;
      last_send_idx = send_idx;
      if (req.is_cancel) check(!send_valid, "no send pulse with a cancel");
      else check(send_valid && send_side == req.side && send_shares == req.shares,
                 "send pulse matches the new order");
    end else begin
      check(!send_valid, "send pulse only with a request");
    end
  endtask

  // Advances n clocks.
  task automatic ticks(input int n);
    repeat (n) tick();
  endtask

  // Presents one snooped ITCH message for one cycle.
  task automatic itch(input logic [7:0] mtype, input logic [7:0] code, input logic [47:0] ts);
    msg       = '0;
    msg.mtype = mtype;
    msg.code  = code;
    msg.ts    = ts;
    msg_fire  = 1'b1;
    tick();
    msg_fire  = 1'b0;
  endtask

  // Presents one OUCH event for one cycle.
  task automatic ouch(input ouch_kind_e kind, input logic [31:0] tok, input logic [31:0] sh);
    evt        = '0;
    evt.kind   = kind;
    evt.token  = tok;
    evt.shares = sh;
    evt_valid  = 1'b1;
    tick();
    evt_valid  = 1'b0;
  endtask

  // Waits up to 10 cycles for a new request and checks one arrived.
  task automatic wait_req(input int n0, input string what);
    for (int i = 0; i < 10 && req_count == n0; i++) tick();
    check(req_count == n0 + 1, what);
  endtask

  // Checks that no request appears for n cycles.
  task automatic expect_quiet(input int n, input string what);
    int n0;
    n0 = req_count;
    ticks(n);
    check(req_count == n0, what);
  endtask

  // Puts every input at a quiet market (queue too long to buy) and pulses reset.
  task automatic do_reset();
    rst = 1'b1; msg = '0; msg_fire = 1'b0; trade_enable = 1'b1; fault = 1'b0;
    bid_valid = 1'b1; bid_price = BID; bid_idx = 10'd10; bid_shares = 24'd1000;
    ask_valid = 1'b1; ask_price = ASK; ask_idx = 10'd11;
    claimed = 1'b0; shares_before = '0; last = 32'd100; deriv = '0;
    evt = '0; evt_valid = 1'b0;
    ticks(3);
    rst = 1'b0;
    tick();
    req_count = 0;
  endtask

  // Opens the trading window with the opening cross.
  task automatic open_window();
    itch("Q", "O", T_DAY);
    check(trade_window, "window open after Q 'O'");
  endtask

  // Makes the bid queue short enough, waits for the buy, then lengthens it again.
  task automatic start_buy(input logic [31:0] tok);
    int n0;
    n0 = req_count;
    bid_shares = 24'd300;  // 300 < 4 * 100
    wait_req(n0, $sformatf("buy token %0d sent", tok));
    bid_shares = 24'd1000;
    check(!last_req.is_cancel && last_req.token == tok && last_req.side &&
          last_req.shares == 32'd100 && last_req.price == bid_price &&
          last_send_idx == bid_idx, $sformatf("buy token %0d fields", tok));
    tick();
    check(state == S_BUY_WORKING, "BUY_WORKING after the buy");
  endtask

  // Checks the latest request is a cancel for `tok` and the state is `st`.
  task automatic check_cancel(input logic [31:0] tok, input logic [2:0] st, input string what);
    check(last_req.is_cancel && last_req.token == tok, what);
    tick();
    check(state == st, {what, ": cancel state"});
  endtask

  // Checks the latest request is a sell for `sh` shares at the ask.
  task automatic check_sell(input logic [31:0] tok, input logic [31:0] sh, input string what);
    check(!last_req.is_cancel && last_req.token == tok && !last_req.side &&
          last_req.shares == sh && last_req.price == ask_price && last_send_idx == ask_idx,
          what);
    tick();
    check(state == S_SELL_WORKING, {what, ": SELL_WORKING"});
  endtask

  // Reset values, the closed window and last == 0 block trading.
  task automatic test_reset_and_gates();
    int n0;
    do_reset();
    check(state == S_IDLE && position == 0 && !trade_window && !req_valid, "reset values");
    bid_shares = 24'd300;
    expect_quiet(10, "no trading before the window opens");
    itch("Q", "C", T_DAY);
    check(!trade_window, "Q 'C' does not open the window");
    last = '0; bid_shares = '0;
    open_window();
    expect_quiet(10, "last == 0 never trades (even an empty queue)");
    n0 = req_count;
    last = 32'd100;
    wait_req(n0, "trades once last > 0");
    check(last_req.token == 1, "first token is 1");
  endtask

  // IDLE -> BUY_WORKING -> LONG -> SELL_WORKING -> IDLE with partial fills.
  task automatic test_round_trip();
    int n0;
    do_reset();
    open_window();
    start_buy(1);
    ouch(OUCH_EXECUTED, 99, 50);
    check(position == 0, "fill for another token ignored");
    claimed = 1'b1; shares_before = 32'd100;
    ouch(OUCH_EXECUTED, 1, 40);
    check(position == 40 && state == S_BUY_WORKING, "partial buy fill");
    ask_valid = 1'b0;  // hold LONG so it can be observed
    ouch(OUCH_EXECUTED, 1, 60);
    tick();
    check(state == S_LONG && position == 100, "LONG after the full fill");
    claimed = 1'b0;
    expect_quiet(5, "LONG waits for an ask");
    n0 = req_count;
    ask_valid = 1'b1;
    wait_req(n0, "sell sent from LONG");
    check_sell(2, 100, "sell token 2 for all shares");
    claimed = 1'b1; shares_before = 32'd50;
    ouch(OUCH_EXECUTED, 2, 100);
    tick();
    check(state == S_IDLE && position == 0, "IDLE after the sell fills");
    claimed = 1'b0;
    expect_quiet(5, "IDLE stays put with a long queue");
  endtask

  // Each buy cancel rule, only after the claim, sent once.
  task automatic test_buy_cancels();
    int n0;
    do_reset();
    open_window();
    // Queue too long.
    start_buy(1);
    shares_before = 32'd500;
    expect_quiet(5, "no cancel before the claim");
    claimed = 1'b1; shares_before = 32'd400;
    expect_quiet(5, "shares_before == FILL_K * last does not cancel");
    n0 = req_count;
    shares_before = 32'd500;
    wait_req(n0, "queue-too-long cancel sent");
    check_cancel(1, S_CANCEL_BUY, "cancel token 1");
    expect_quiet(5, "cancel sent once");
    ouch(OUCH_CANCELED, 99, 100);
    check(state == S_CANCEL_BUY, "Canceled for another token ignored");
    ouch(OUCH_CANCELED, 1, 100);
    check(state == S_IDLE && position == 0, "canceled with nothing filled -> IDLE");
    claimed = 1'b0; shares_before = 32'd0;
    // Derivative drop.
    start_buy(2);
    claimed = 1'b1; deriv = -33'sd1000;
    expect_quiet(5, "deriv == -DERIV_DROP does not cancel");
    n0 = req_count;
    deriv = -33'sd1001;
    wait_req(n0, "deriv-drop cancel sent");
    check_cancel(2, S_CANCEL_BUY, "cancel token 2");
    ouch(OUCH_CANCELED, 2, 100);
    check(state == S_IDLE, "deriv cancel -> IDLE");
    claimed = 1'b0;
    // IDLE does not enter while deriv < -DERIV_DROP (deviation, board #53), even with a
    // short bid queue; the buy goes out once deriv recovers (-DERIV_DROP is not a drop).
    bid_shares = 24'd300;
    expect_quiet(10, "no buy while deriv < -DERIV_DROP");
    check(state == S_IDLE, "IDLE holds while deriv is dropping");
    deriv = -33'sd1000;
    start_buy(3);
    deriv = '0;
    // Best bid moved above our price (on buy token 3).
    claimed = 1'b1;
    n0 = req_count;
    bid_price = BID + 32'd100;
    wait_req(n0, "bid-moved-up cancel sent");
    check_cancel(3, S_CANCEL_BUY, "cancel token 3");
    ouch(OUCH_CANCELED, 3, 100);
    check(state == S_IDLE, "bid cancel -> IDLE");
    claimed = 1'b0; bid_price = BID;
    // trade_enable low cancels an in-flight (unclaimed) order and blocks new ones.
    start_buy(4);
    n0 = req_count;
    trade_enable = 1'b0;
    wait_req(n0, "disable cancels the in-flight order");
    check_cancel(4, S_CANCEL_BUY, "cancel token 4");
    ouch(OUCH_CANCELED, 4, 100);
    bid_shares = 24'd300;
    expect_quiet(10, "no buy while disabled");
    bid_shares = 24'd1000;
    trade_enable = 1'b1;
  endtask

  // Partial fill + cancel -> LONG, fills during a cancel, sell cancel rules and rejoin.
  task automatic test_partial_and_sell();
    int n0;
    do_reset();
    open_window();
    start_buy(1);
    claimed = 1'b1;
    ouch(OUCH_EXECUTED, 1, 30);
    n0 = req_count;
    shares_before = 32'd500;
    wait_req(n0, "cancel after a partial fill");
    check_cancel(1, S_CANCEL_BUY, "cancel token 1");
    ouch(OUCH_EXECUTED, 1, 20);
    check(position == 50 && state == S_CANCEL_BUY, "fill during CANCEL_BUY counted");
    ask_valid = 1'b0;
    claimed = 1'b0; shares_before = '0;
    ouch(OUCH_CANCELED, 1, 50);
    check(state == S_LONG && position == 50, "canceled after a partial fill -> LONG");
    expect_quiet(3, "LONG holds without an ask");
    n0 = req_count;
    ask_valid = 1'b1;
    wait_req(n0, "sell the partial position");
    check_sell(2, 50, "sell token 2 for 50");
    // Ask moved below our price, then rejoin at the new ask.
    claimed = 1'b1;
    n0 = req_count;
    ask_price = ASK - 32'd100;
    wait_req(n0, "ask-moved-down cancel sent");
    check_cancel(2, S_CANCEL_SELL, "cancel token 2");
    claimed = 1'b0;
    n0 = req_count;
    ouch(OUCH_CANCELED, 2, 50);
    check(state == S_LONG, "CANCEL_SELL -> LONG");
    wait_req(n0, "rejoin sell sent");
    check_sell(3, 50, "rejoin token 3 at the new ask");
    // A long ask queue does NOT cancel the sell (deliberate deviation, see decision.sv).
    claimed = 1'b1;
    shares_before = 32'd500;
    expect_quiet(10, "long ask queue does not cancel the sell");
    check(state == S_SELL_WORKING, "still SELL_WORKING with a long ask queue");
    // Ask moves down again, then the full fill beats the cancel.
    n0 = req_count;
    ask_price = ASK - 32'd200;
    wait_req(n0, "second ask-moved-down cancel sent");
    check_cancel(3, S_CANCEL_SELL, "cancel token 3");
    ouch(OUCH_EXECUTED, 3, 50);
    tick();
    check(state == S_IDLE && position == 0, "full fill during CANCEL_SELL -> IDLE");
    claimed = 1'b0; shares_before = '0;
    expect_quiet(5, "no orders after the sell completes");
  endtask

  // Halts pause (and cancel) without latching; H 'T' does not resume, Q 'H' does.
  task automatic test_halt();
    int n0;
    do_reset();
    open_window();
    start_buy(1);
    n0 = req_count;
    itch("H", "H", T_DAY);
    check(!trade_window, "H 'H' pauses the window");
    wait_req(n0, "pause cancels the working buy");
    check_cancel(1, S_CANCEL_BUY, "cancel token 1");
    ouch(OUCH_CANCELED, 1, 100);
    check(state == S_IDLE, "back to IDLE in the pause");
    bid_shares = 24'd300;
    expect_quiet(10, "no buy while paused");
    itch("H", "T", T_DAY);
    check(!trade_window, "H 'T' does not resume");
    expect_quiet(5, "still no buy after H 'T'");
    n0 = req_count;
    itch("Q", "H", T_DAY);
    check(trade_window, "Q 'H' resumes");
    wait_req(n0, "buy after the resume (pause did not latch)");
    check(last_req.token == 2 && !last_req.is_cancel, "buy token 2");
    bid_shares = 24'd1000;
    tick();
    // A pause in LONG holds the shares; resume sells.
    ask_valid = 1'b0;
    ouch(OUCH_EXECUTED, 2, 100);
    tick();
    check(state == S_LONG, "LONG before the pause");
    itch("H", "P", T_DAY);
    ask_valid = 1'b1;
    expect_quiet(5, "LONG holds while paused");
    check(state == S_LONG && position == 100, "still LONG with 100");
    n0 = req_count;
    itch("Q", "H", T_DAY);
    wait_req(n0, "sell after the resume");
    check_sell(3, 100, "sell token 3");
    // A pause in SELL_WORKING cancels; LONG holds; resume re-posts.
    n0 = req_count;
    itch("H", "H", T_DAY);
    wait_req(n0, "pause cancels the working sell");
    check_cancel(3, S_CANCEL_SELL, "cancel token 3");
    ouch(OUCH_CANCELED, 3, 100);
    expect_quiet(5, "LONG holds after the sell cancel");
    check(state == S_LONG && position == 100, "holding 100 in the pause");
    n0 = req_count;
    itch("Q", "H", T_DAY);
    wait_req(n0, "re-post after the resume");
    check_sell(4, 100, "sell token 4");
    ouch(OUCH_EXECUTED, 4, 100);
    tick();
    check(state == S_IDLE && position == 0, "round trip complete after the halt");
  endtask

  // Each close path ends the window for good.
  task automatic test_close();
    int n0;
    do_reset();
    open_window();
    itch("S", "Q", T_DAY);
    check(trade_window, "S 'Q' leaves the window open");
    itch("A", 8'd0, GUARD - 48'd1);
    check(trade_window, "ts just below the guard leaves it open");
    start_buy(1);
    n0 = req_count;
    itch("A", 8'd0, GUARD);
    check(!trade_window, "ts == CLOSE_GUARD_TS closes the window");
    wait_req(n0, "close cancels the working buy");
    check_cancel(1, S_CANCEL_BUY, "cancel token 1");
    ouch(OUCH_CANCELED, 1, 100);
    itch("Q", "O", T_DAY);
    itch("Q", "H", T_DAY);
    check(!trade_window, "closed window never reopens");
    bid_shares = 24'd300;
    expect_quiet(10, "no buy after the close");
    do_reset();
    open_window();
    itch("S", "M", T_DAY);
    check(!trade_window, "S 'M' closes the window");
    itch("Q", "O", T_DAY);
    check(!trade_window, "S 'M' close is final");
    do_reset();
    open_window();
    itch("S", "E", T_DAY);
    check(!trade_window, "S 'E' closes the window");
  endtask

  // A fault blocks orders, cancels working ones and holds the position forever.
  task automatic test_fault();
    int n0;
    do_reset();
    open_window();
    fault = 1'b1;
    bid_shares = 24'd300;
    expect_quiet(10, "fault in IDLE blocks the buy");
    // Fault while buying with a partial fill.
    do_reset();
    open_window();
    start_buy(1);
    claimed = 1'b1;
    ouch(OUCH_EXECUTED, 1, 40);
    n0 = req_count;
    fault = 1'b1;
    wait_req(n0, "fault cancels the working buy");
    check_cancel(1, S_CANCEL_BUY, "cancel token 1");
    claimed = 1'b0;
    ouch(OUCH_CANCELED, 1, 60);
    check(state == S_LONG && position == 40, "fault: LONG holding 40");
    bid_shares = 24'd300;
    expect_quiet(50, "fault: no sell while holding");
    check(state == S_LONG && position == 40, "fault: still holding 40");
    // Fault while selling an in-flight order.
    do_reset();
    open_window();
    start_buy(1);
    ouch(OUCH_EXECUTED, 1, 100);
    wait_req(1, "sell sent");
    check_sell(2, 100, "sell token 2");
    ouch(OUCH_EXECUTED, 2, 30);
    n0 = req_count;
    fault = 1'b1;
    wait_req(n0, "fault cancels the in-flight sell");
    check_cancel(2, S_CANCEL_SELL, "cancel token 2");
    ouch(OUCH_CANCELED, 2, 70);
    expect_quiet(50, "fault: blocked forever");
    check(state == S_LONG && position == 70, "fault: holding the remaining 70");
  endtask

  // Runs every test and prints the verdict.
  initial begin
    test_reset_and_gates();
    test_round_trip();
    test_buy_cancels();
    test_partial_and_sell();
    test_halt();
    test_close();
    test_fault();
    if (n_fail == 0) begin
      $display("PASS tb_decision: %0d checks", n_checks);
      $finish;
    end else begin
      $display("FAIL tb_decision: %0d of %0d checks failed", n_fail, n_checks);
      $fatal(1);
    end
  end

endmodule
