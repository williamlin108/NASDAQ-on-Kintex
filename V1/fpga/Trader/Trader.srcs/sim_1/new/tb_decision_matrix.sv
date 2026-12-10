`timescale 1ns / 1ps
/*
 * Self-checking Verilator unit testbench for decision_matrix.sv covering symmetric
 * 0+ Long/Short entries, backpressure, queue-abandon cancels, race fills, atomic
 * Replace-IOC 0-tick scratches, multi-tick IOC stop retries, halts, and watchdogs.
 */

module tb_decision_matrix;
  import hft_pkg::*;

  localparam logic [31:0]        LOT_SHARES   = 32'd100;
  localparam logic [31:0]        MAX_AHEAD    = 32'd200;
  localparam logic [31:0]        TOO_DEEP     = 32'd500;
  localparam logic [31:0]        MIN_BACKING  = 32'd300;
  localparam logic [31:0]        SCRATCH_MIN  = 32'd200;
  localparam logic signed [31:0] ENTRY_FLOW   = 32'sd100;
  localparam logic signed [31:0] TOXIC_FLOW   = 32'sd300;
  localparam int unsigned        BUILD_TO_CYC = 20;
  localparam int unsigned        COOLDOWN_CYC = 8;

  logic                  clk;
  logic                  rst_n;
  logic                  trading_enable_i;
  logic                  trading_halted_i;
  logic [31:0]           cfg_base_price_i;
  bbo_queue_t            bbo_i;
  vol_signal_t           vol_sig_i;
  logic [PRICE_BITS-1:0] query_price_idx_o;
  logic                  order_sent_valid_o;
  side_e                 order_sent_side_o;
  logic [PRICE_BITS-1:0] order_sent_price_idx_o;
  logic [31:0]           order_sent_shares_o;
  logic                  order_clear_o;
  ouch_tx_cmd_t          ouch_tx_o;
  logic                  ouch_tx_ready_i;
  ouch_rx_evt_t          ouch_rx_i;
  trader_state_e         state_o;
  logic signed [31:0]    position_shares_o;
  logic [31:0]           trades_won_o;
  logic [31:0]           trades_scratched_o;
  logic [31:0]           trades_stopped_o;

  int unsigned tests_passed;

  initial begin
    clk = 1'b0;
    forever #3.2 clk = ~clk;
  end

  decision_matrix #(
    .DEFAULT_LOT_SHARES   (LOT_SHARES),
    .CFG_MAX_AHEAD        (MAX_AHEAD),
    .CFG_TOO_DEEP         (TOO_DEEP),
    .CFG_MIN_BACKING      (MIN_BACKING),
    .CFG_SCRATCH_MIN      (SCRATCH_MIN),
    .CFG_ENTRY_FLOW       (ENTRY_FLOW),
    .CFG_TOXIC_FLOW       (TOXIC_FLOW),
    .CFG_BUILD_TIMEOUT_CYC(BUILD_TO_CYC),
    .CFG_COOLDOWN_CYC     (COOLDOWN_CYC)
  ) dut (
    .clk                   (clk),
    .rst_n                 (rst_n),
    .trading_enable_i      (trading_enable_i),
    .trading_halted_i      (trading_halted_i),
    .cfg_base_price_i      (cfg_base_price_i),
    .bbo_i                 (bbo_i),
    .vol_sig_i             (vol_sig_i),
    .query_price_idx_o     (query_price_idx_o),
    .order_sent_valid_o    (order_sent_valid_o),
    .order_sent_side_o     (order_sent_side_o),
    .order_sent_price_idx_o(order_sent_price_idx_o),
    .order_sent_shares_o   (order_sent_shares_o),
    .order_clear_o         (order_clear_o),
    .ouch_tx_o             (ouch_tx_o),
    .ouch_tx_ready_i       (ouch_tx_ready_i),
    .ouch_rx_i             (ouch_rx_i),
    .state_o               (state_o),
    .position_shares_o     (position_shares_o),
    .trades_won_o          (trades_won_o),
    .trades_scratched_o    (trades_scratched_o),
    .trades_stopped_o      (trades_stopped_o)
  );

  /* Fail immediately with a descriptive assertion message if cond is false. */
  task automatic check(input logic cond, input string msg);
    if (!cond) begin
      $display("FAIL [%0t]: %s (state=%0d pos=%0d won=%0d scr=%0d stp=%0d)",
               $time, msg, state_o, position_shares_o,
               trades_won_o, trades_scratched_o, trades_stopped_o);
      $fatal(1);
    end
  endtask

  /* Advance simulation by n rising clock edges and settle NBA updates. */
  task automatic step_clk(input int unsigned n = 1);
    repeat (n) begin
      @(posedge clk);
      #1ps;
    end
  endtask

  /* Reset DUT and initialize neutral market/book inputs. */
  task automatic reset_dut();
    rst_n            = 1'b0;
    trading_enable_i = 1'b0;
    trading_halted_i = 1'b0;
    cfg_base_price_i = DEFAULT_BASE_PX;
    bbo_i            = '0;
    vol_sig_i        = '0;
    ouch_tx_ready_i  = 1'b1;
    ouch_rx_i        = '0;
    step_clk(4);
    rst_n = 1'b1;
    step_clk(2);
  endtask

  /* Configure a 1-tick BBO with neutral flow so entry stays quiescent until armed. */
  task automatic set_neutral_bbo(
    input logic [PRICE_BITS-1:0] bid_idx,
    input logic [31:0]           bid_sh,
    input logic [31:0]           ask_sh
  );
    bbo_i.bid_valid          = 1'b1;
    bbo_i.best_bid_idx       = bid_idx;
    bbo_i.best_bid_shares    = bid_sh;
    bbo_i.ask_valid          = 1'b1;
    bbo_i.best_ask_idx       = bid_idx + 10'd1;
    bbo_i.best_ask_shares    = ask_sh;
    bbo_i.my_order_active    = 1'b0;
    bbo_i.my_shares_before   = 32'd0;
    bbo_i.my_shares_after    = 32'd400;
    bbo_i.queried_bid_shares = 32'd500;
    bbo_i.queried_ask_shares = 32'd500;
    vol_sig_i                = '0;
  endtask

  /* Drive a 1-cycle inbound OUCH exchange event onto ouch_rx_i. */
  task automatic pulse_ouch_rx(
    input ouch_evt_e   evt,
    input logic [31:0] token,
    input logic [31:0] exec_shares = 32'd0,
    input logic [31:0] exec_price  = 32'd0
  );
    ouch_rx_i.valid       = 1'b1;
    ouch_rx_i.evt         = evt;
    ouch_rx_i.token       = token;
    ouch_rx_i.order_ref   = {32'hCAFE_0000, token};
    ouch_rx_i.exec_shares = exec_shares;
    ouch_rx_i.exec_price  = exec_price;
    step_clk(1);
    ouch_rx_i = '0;
  endtask

  /* Wait out post-trade cooldown in neutral conditions and confirm FSM_IDLE. */
  task automatic wait_cooldown();
    vol_sig_i = '0;
    step_clk(COOLDOWN_CYC + 2);
    check(state_o == FSM_IDLE, "expected FSM_IDLE after cooldown");
  endtask

  /* Test 1: verify reset defaults, halt state transitions, and all entry guards. */
  task automatic run_test_guards();
    check(state_o == FSM_IDLE && position_shares_o == 0, "reset state");

    set_neutral_bbo(10'd100, 32'd150, 32'd300);
    vol_sig_i.net_flow = 32'sd150;
    vol_sig_i.dv_buy   = 32'sd25;

    // Disabled trading must block entry.
    step_clk(2);
    check(state_o == FSM_IDLE && !ouch_tx_o.valid, "trading_enable_i=0 guard");

    // Halt must jump to FSM_HALTED and block entry until deasserted.
    trading_enable_i = 1'b1;
    trading_halted_i = 1'b1;
    step_clk(1);
    check(state_o == FSM_HALTED && !ouch_tx_o.valid, "enter FSM_HALTED");
    step_clk(2);
    check(state_o == FSM_HALTED, "remain FSM_HALTED while halted");
    trading_halted_i = 1'b0;
    step_clk(1);
    check(state_o == FSM_IDLE, "exit FSM_HALTED on clear");

    // Wide spread, boundary indices, deep queue, negative dv, and ask wall guards.
    bbo_i.best_ask_idx = 10'd102;
    step_clk(1);
    check(state_o == FSM_IDLE, "2-tick spread guard");

    set_neutral_bbo(10'd0, 32'd100, 32'd200);
    vol_sig_i.net_flow = 32'sd150;
    vol_sig_i.dv_buy   = 32'sd10;
    step_clk(1);
    check(state_o == FSM_IDLE, "best_bid_idx==0 guard");

    set_neutral_bbo(10'd1022, 32'd100, 32'd200);
    vol_sig_i.net_flow = 32'sd150;
    vol_sig_i.dv_buy   = 32'sd10;
    step_clk(1);
    check(state_o == FSM_IDLE, "best_ask_idx==1023 guard");

    set_neutral_bbo(10'd100, 32'd100, 32'd801); // > (100<<2)+400 = 800
    vol_sig_i.net_flow = 32'sd150;
    vol_sig_i.dv_buy   = 32'sd10;
    step_clk(1);
    check(state_o == FSM_IDLE, "opposite ask wall guard");

    vol_sig_i = '0;
    tests_passed++;
  endtask

  /* Test 2: verify Long +1 tick win lifecycle, TX backpressure, and cooldown. */
  task automatic run_test_long_win();
    logic [31:0] entry_tok;
    logic [31:0] exit_tok;

    set_neutral_bbo(10'd100, 32'd150, 32'd800);
    ouch_tx_ready_i    = 1'b0;
    vol_sig_i.net_flow = 32'sd120;
    vol_sig_i.dv_buy   = 32'sd10;
    step_clk(1);

    check(state_o == FSM_JOINING, "Long entry -> FSM_JOINING");
    check(order_sent_valid_o && order_sent_side_o == SIDE_BID &&
          order_sent_price_idx_o == 10'd100 && order_sent_shares_o == LOT_SHARES,
          "Long order_sent_valid_o pulse");
    check(query_price_idx_o == 10'd100, "query_price_idx_o tracks entry");
    check(ouch_tx_o.valid && ouch_tx_o.cmd == OUCH_CMD_ENTER_LIMIT &&
          ouch_tx_o.side == SIDE_BID && ouch_tx_o.new_token == 32'd1 &&
          ouch_tx_o.price == idx_to_price(10'd100, cfg_base_price_i),
          "Long ENTER_LIMIT fields");
    entry_tok = ouch_tx_o.new_token;

    // Hold ready low for 3 cycles and confirm valid/payload remain stable.
    vol_sig_i = '0;
    step_clk(3);
    check(ouch_tx_o.valid && ouch_tx_o.new_token == entry_tok && !order_sent_valid_o,
          "ouch_tx_o held steady under backpressure");
    ouch_tx_ready_i = 1'b1;
    step_clk(1);
    check(!ouch_tx_o.valid, "ouch_tx_o cleared after ready handshake");

    pulse_ouch_rx(OUCH_EVT_ACCEPTED, entry_tok);
    check(state_o == FSM_RESTING_ENTRY, "ACCEPTED -> FSM_RESTING_ENTRY");

    ouch_rx_i.valid       = 1'b1;
    ouch_rx_i.evt         = OUCH_EVT_EXECUTED;
    ouch_rx_i.token       = entry_tok;
    ouch_rx_i.exec_shares = LOT_SHARES;
    step_clk(1);
    ouch_rx_i = '0;

    check(state_o == FSM_SEEKING_PROFIT && position_shares_o == 32'sd100 && order_clear_o,
          "Long fill -> FSM_SEEKING_PROFIT");
    check(ouch_tx_o.valid && ouch_tx_o.cmd == OUCH_CMD_ENTER_LIMIT &&
          ouch_tx_o.side == SIDE_ASK && ouch_tx_o.price_idx == 10'd101 &&
          ouch_tx_o.price == idx_to_price(10'd101, cfg_base_price_i),
          "Long +1 tick exit order");
    exit_tok = ouch_tx_o.new_token;
    step_clk(1);

    pulse_ouch_rx(OUCH_EVT_ACCEPTED, exit_tok);
    check(state_o == FSM_SEEKING_PROFIT, "exit order resting");

    ouch_rx_i.valid       = 1'b1;
    ouch_rx_i.evt         = OUCH_EVT_EXECUTED;
    ouch_rx_i.token       = exit_tok;
    ouch_rx_i.exec_shares = LOT_SHARES;
    step_clk(1);
    ouch_rx_i = '0;

    check(state_o == FSM_IDLE && position_shares_o == 32'sd0 &&
          trades_won_o == 32'd1 && order_clear_o, "Long +1 tick win");

    // Verify cooldown suppresses immediate re-entry.
    vol_sig_i.net_flow = 32'sd200;
    vol_sig_i.dv_buy   = 32'sd50;
    step_clk(2);
    check(state_o == FSM_IDLE && !ouch_tx_o.valid, "cooldown blocks re-entry");
    wait_cooldown();
    tests_passed++;
  endtask

  /* Test 3: verify symmetric Short ask-join entry and immediate-fill +1 tick win. */
  task automatic run_test_short_win();
    logic [31:0] entry_tok;
    logic [31:0] exit_tok;

    set_neutral_bbo(10'd200, 32'd600, 32'd120);
    vol_sig_i.net_flow = -32'sd140;
    vol_sig_i.dv_sell  = 32'sd30;
    step_clk(1);
    vol_sig_i = '0;

    check(state_o == FSM_JOINING && order_sent_valid_o &&
          order_sent_side_o == SIDE_ASK && order_sent_price_idx_o == 10'd201,
          "Short entry -> FSM_JOINING");
    check(ouch_tx_o.valid && ouch_tx_o.side == SIDE_ASK &&
          ouch_tx_o.price_idx == 10'd201 && query_price_idx_o == 10'd201,
          "Short ENTER_LIMIT at best_ask_idx");
    entry_tok = ouch_tx_o.new_token;
    step_clk(1);

    // Direct execution in FSM_JOINING before ACCEPTED.
    pulse_ouch_rx(OUCH_EVT_EXECUTED, entry_tok, LOT_SHARES);
    check(state_o == FSM_SEEKING_PROFIT && position_shares_o == -32'sd100,
          "Short fill -> -100 shares");
    check(ouch_tx_o.valid && ouch_tx_o.cmd == OUCH_CMD_ENTER_LIMIT &&
          ouch_tx_o.side == SIDE_BID && ouch_tx_o.price_idx == 10'd200,
          "Short -1 tick buy-to-cover exit order");
    exit_tok = ouch_tx_o.new_token;
    step_clk(1);

    pulse_ouch_rx(OUCH_EVT_EXECUTED, exit_tok, LOT_SHARES);
    check(state_o == FSM_IDLE && position_shares_o == 32'sd0 &&
          trades_won_o == 32'd2, "Short +1 tick win");
    wait_cooldown();
    tests_passed++;
  endtask

  /* Test 4a/4b: verify beat-in-queue and weak-queue-backing cancel triggers. */
  task automatic run_test_entry_cancels();
    logic [31:0] tok;

    // 4a: Beat in queue (my_shares_before > CFG_TOO_DEEP).
    set_neutral_bbo(10'd150, 32'd100, 32'd300);
    vol_sig_i.net_flow = 32'sd150;
    vol_sig_i.dv_buy   = 32'sd10;
    step_clk(1);
    vol_sig_i = '0;
    tok       = ouch_tx_o.new_token;
    step_clk(1);
    pulse_ouch_rx(OUCH_EVT_ACCEPTED, tok);

    bbo_i.my_order_active  = 1'b1;
    bbo_i.my_shares_before = TOO_DEEP + 32'd1;
    step_clk(1);
    check(state_o == FSM_CANCEL_PENDING && ouch_tx_o.valid &&
          ouch_tx_o.cmd == OUCH_CMD_CANCEL && ouch_tx_o.orig_token == tok,
          "beat-in-queue triggers OUCH_CMD_CANCEL");
    step_clk(1);
    pulse_ouch_rx(OUCH_EVT_CANCELED, tok);
    check(state_o == FSM_IDLE && position_shares_o == 32'sd0, "cancel -> FSM_IDLE");
    wait_cooldown();

    // 4b: Weak backing after CFG_BUILD_TIMEOUT_CYC.
    set_neutral_bbo(10'd160, 32'd100, 32'd300);
    bbo_i.my_shares_after = MIN_BACKING - 32'd1;
    vol_sig_i.net_flow    = 32'sd150;
    vol_sig_i.dv_buy      = 32'sd10;
    step_clk(1);
    vol_sig_i = '0;
    tok       = ouch_tx_o.new_token;
    step_clk(1);
    pulse_ouch_rx(OUCH_EVT_ACCEPTED, tok);

    step_clk(BUILD_TO_CYC - 2);
    check(state_o == FSM_RESTING_ENTRY, "still resting before build timeout");
    step_clk(3);
    check(state_o == FSM_CANCEL_PENDING, "weak queue backing triggers cancel");
    pulse_ouch_rx(OUCH_EVT_CANCELED, tok);
    check(state_o == FSM_IDLE, "weak queue cancel complete");
    wait_cooldown();
    tests_passed++;
  endtask

  /* Test 4c/4d: verify race fill on cancel and partial-fill halt flatten. */
  task automatic run_test_cancel_races_and_partial();
    logic [31:0] tok;
    logic [31:0] exit_tok;

    // 4c: Toxic flow triggers cancel on Short entry, but race fill wins before cancel!
    set_neutral_bbo(10'd220, 32'd300, 32'd100);
    vol_sig_i.net_flow = -32'sd150;
    vol_sig_i.dv_sell  = 32'sd20;
    step_clk(1);
    vol_sig_i = '0;
    tok       = ouch_tx_o.new_token;
    step_clk(1);
    pulse_ouch_rx(OUCH_EVT_ACCEPTED, tok);

    vol_sig_i.net_flow = TOXIC_FLOW; // Toxic buy flow against Short resting entry
    step_clk(1);
    vol_sig_i = '0;
    check(state_o == FSM_CANCEL_PENDING && ouch_tx_o.cmd == OUCH_CMD_CANCEL,
          "toxic flow cancel");

    // Race fill arrives while in FSM_CANCEL_PENDING!
    pulse_ouch_rx(OUCH_EVT_EXECUTED, tok, LOT_SHARES);
    check(state_o == FSM_SEEKING_PROFIT && position_shares_o == -32'sd100,
          "race fill in FSM_CANCEL_PENDING -> FSM_SEEKING_PROFIT");
    exit_tok = ouch_tx_o.new_token;
    step_clk(1);
    pulse_ouch_rx(OUCH_EVT_EXECUTED, exit_tok, LOT_SHARES);
    check(state_o == FSM_IDLE && trades_won_o == 32'd3, "race fill exited for win");
    wait_cooldown();

    // 4d: Partial fill (40 sh) in FSM_RESTING_ENTRY + halt cancel -> flatten 40 sh!
    set_neutral_bbo(10'd240, 32'd100, 32'd300);
    vol_sig_i.net_flow = 32'sd150;
    vol_sig_i.dv_buy   = 32'sd10;
    step_clk(1);
    vol_sig_i = '0;
    tok       = ouch_tx_o.new_token;
    step_clk(1);
    pulse_ouch_rx(OUCH_EVT_ACCEPTED, tok);

    pulse_ouch_rx(OUCH_EVT_EXECUTED, tok, 32'd40);
    check(state_o == FSM_RESTING_ENTRY && position_shares_o == 32'sd40,
          "partial entry fill keeps remaining shares resting");

    trading_halted_i = 1'b1;
    step_clk(1);
    check(state_o == FSM_CANCEL_PENDING, "halt cancels remaining resting shares");
    step_clk(1);
    pulse_ouch_rx(OUCH_EVT_CANCELED, tok);
    check(state_o == FSM_FLATTEN_STOP && ouch_tx_o.valid &&
          ouch_tx_o.cmd == OUCH_CMD_ENTER_IOC && ouch_tx_o.side == SIDE_ASK &&
          ouch_tx_o.price_idx == 10'd239 && ouch_tx_o.shares == 32'd40,
          "partial position flattened via IOC on cancel");
    exit_tok = ouch_tx_o.new_token;
    step_clk(1);

    pulse_ouch_rx(OUCH_EVT_EXECUTED, exit_tok, 32'd40);
    check(state_o == FSM_IDLE && position_shares_o == 32'sd0 &&
          trades_stopped_o == 32'd1, "partial position flattened to zero");
    step_clk(1);
    check(state_o == FSM_HALTED, "transitions to FSM_HALTED while halt persists");
    trading_halted_i = 1'b0;
    step_clk(1);
    wait_cooldown();
    tests_passed++;
  endtask

  /* Test 5: verify atomic Replace-IOC 0-tick scratch and race +1 tick win. */
  task automatic run_test_scratches();
    logic [31:0] ent_tok;
    logic [31:0] prof_tok;
    logic [31:0] repl_tok;

    // 5a: Long scratch on cushion <= CFG_SCRATCH_MIN (with exchange 'C'(orig) + 'E'(new)).
    set_neutral_bbo(10'd300, 32'd120, 32'd300);
    vol_sig_i.net_flow = 32'sd150;
    vol_sig_i.dv_buy   = 32'sd20;
    step_clk(1);
    vol_sig_i = '0;
    ent_tok   = ouch_tx_o.new_token;
    step_clk(1);
    pulse_ouch_rx(OUCH_EVT_EXECUTED, ent_tok, LOT_SHARES);
    prof_tok = ouch_tx_o.new_token;
    step_clk(1); // Complete exit ENTER_LIMIT handshake (now in-flight)

    bbo_i.queried_bid_shares = SCRATCH_MIN; // Eroded cushion triggers atomic scratch
    step_clk(1);
    check(state_o == FSM_SCRATCHING && ouch_tx_o.valid &&
          ouch_tx_o.cmd == OUCH_CMD_REPLACE_IOC && ouch_tx_o.side == SIDE_ASK &&
          ouch_tx_o.price_idx == 10'd300 && ouch_tx_o.shares == LOT_SHARES &&
          ouch_tx_o.orig_token == prof_tok,
          "atomic OUCH_CMD_REPLACE_IOC issued at entry_price_idx");
    repl_tok = ouch_tx_o.new_token;
    step_clk(1);

    // Exchange sends 'C' on orig_token followed by 'E' on replace_token.
    pulse_ouch_rx(OUCH_EVT_CANCELED, prof_tok);
    check(state_o == FSM_SCRATCHING, "stays in FSM_SCRATCHING awaiting replace_token");
    pulse_ouch_rx(OUCH_EVT_EXECUTED, repl_tok, LOT_SHARES);
    check(state_o == FSM_IDLE && position_shares_o == 32'sd0 &&
          trades_scratched_o == 32'd1, "0-tick scratch recorded");
    wait_cooldown();

    // 5b: Short scratch triggered by adverse BBO -> race +1 tick win on active_token!
    set_neutral_bbo(10'd310, 32'd300, 32'd120);
    vol_sig_i.net_flow = -32'sd150;
    vol_sig_i.dv_sell  = 32'sd20;
    step_clk(1);
    vol_sig_i = '0;
    ent_tok   = ouch_tx_o.new_token;
    step_clk(1);
    pulse_ouch_rx(OUCH_EVT_EXECUTED, ent_tok, LOT_SHARES);
    prof_tok = ouch_tx_o.new_token;
    step_clk(1);

    // Best ask jumps above entry_price_idx (311 -> 312), firing Short scratch.
    bbo_i.best_ask_idx = 10'd312;
    step_clk(1);
    check(state_o == FSM_SCRATCHING && ouch_tx_o.cmd == OUCH_CMD_REPLACE_IOC &&
          ouch_tx_o.side == SIDE_BID && ouch_tx_o.price_idx == 10'd311,
          "Short atomic REPLACE_IOC at entry ask");
    step_clk(1);

    // Original +1 tick order filled before Replace arrived!
    pulse_ouch_rx(OUCH_EVT_EXECUTED, prof_tok, LOT_SHARES);
    check(state_o == FSM_IDLE && position_shares_o == 32'sd0 &&
          trades_won_o == 32'd4 && trades_scratched_o == 32'd1,
          "race fill on active_token counted as +1 tick win");
    wait_cooldown();
    tests_passed++;
  endtask

  /* Test 6: verify failed scratch -> stop-out retry at opposite BBO and join watchdog. */
  task automatic run_test_stop_retry_and_watchdog();
    logic [31:0] ent_tok;
    logic [31:0] repl_tok;
    logic [31:0] stop1_tok;
    logic [31:0] stop2_tok;

    // 6a: Scratch IOC cancels -> stop IOC @ 399 cancels -> retry at best_bid_idx (397).
    set_neutral_bbo(10'd400, 32'd100, 32'd300);
    vol_sig_i.net_flow = 32'sd150;
    vol_sig_i.dv_buy   = 32'sd10;
    step_clk(1);
    vol_sig_i = '0;
    ent_tok   = ouch_tx_o.new_token;
    step_clk(1);
    pulse_ouch_rx(OUCH_EVT_EXECUTED, ent_tok, LOT_SHARES);
    step_clk(1);

    bbo_i.queried_bid_shares = 32'd0;
    step_clk(1);
    check(state_o == FSM_SCRATCHING, "enter FSM_SCRATCHING");
    repl_tok = ouch_tx_o.new_token;
    step_clk(1);

    // Cushion vanished before Replace-IOC arrived -> CANCELED on replace_token.
    pulse_ouch_rx(OUCH_EVT_CANCELED, repl_tok);
    check(state_o == FSM_FLATTEN_STOP && ouch_tx_o.valid &&
          ouch_tx_o.cmd == OUCH_CMD_ENTER_IOC && ouch_tx_o.side == SIDE_ASK &&
          ouch_tx_o.price_idx == 10'd399 && ouch_tx_o.shares == LOT_SHARES,
          "scratch miss triggers 1-tick-worse ENTER_IOC at 399");
    stop1_tok = ouch_tx_o.new_token;
    step_clk(1);

    // Market drops further to 397/398; first stop IOC @ 399 cancels!
    bbo_i.best_bid_idx = 10'd397;
    bbo_i.best_ask_idx = 10'd398;
    pulse_ouch_rx(OUCH_EVT_CANCELED, stop1_tok);
    check(state_o == FSM_FLATTEN_STOP && ouch_tx_o.valid &&
          ouch_tx_o.cmd == OUCH_CMD_ENTER_IOC && ouch_tx_o.side == SIDE_ASK &&
          ouch_tx_o.price_idx == 10'd397 && ouch_tx_o.shares == LOT_SHARES,
          "canceled stop IOC retries at current opposite BBO (397)");
    stop2_tok = ouch_tx_o.new_token;
    step_clk(1);

    pulse_ouch_rx(OUCH_EVT_EXECUTED, stop2_tok, LOT_SHARES);
    check(state_o == FSM_IDLE && position_shares_o == 32'sd0 &&
          trades_stopped_o == 32'd2, "retried stop IOC flattened position");
    wait_cooldown();

    // 6b: FSM_JOINING watchdog timeout when exchange never responds.
    set_neutral_bbo(10'd450, 32'd100, 32'd300);
    vol_sig_i.net_flow = 32'sd150;
    vol_sig_i.dv_buy   = 32'sd10;
    step_clk(1);
    vol_sig_i = '0;
    check(state_o == FSM_JOINING, "entered FSM_JOINING for watchdog test");
    step_clk(BUILD_TO_CYC + 2);
    check(state_o == FSM_IDLE && position_shares_o == 32'sd0,
          "FSM_JOINING watchdog recovered to FSM_IDLE");
    wait_cooldown();
    tests_passed++;
  endtask

  initial begin
    tests_passed = 0;
    reset_dut();
    run_test_guards();
    run_test_long_win();
    run_test_short_win();
    run_test_entry_cancels();
    run_test_cancel_races_and_partial();
    run_test_scratches();
    run_test_stop_retry_and_watchdog();

    $display("PASS: tb_decision_matrix (%0d/7 test suites passed; won=%0d, scratched=%0d, stopped=%0d, final_pos=%0d)",
             tests_passed, trades_won_o, trades_scratched_o, trades_stopped_o, position_shares_o);
    $finish;
  end

endmodule
