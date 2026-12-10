`timescale 1ns / 1ps
/*
 * Self-checking Verilator unit testbench for memoryHandler and spread_tracker.
 *
 * Covers:
 *   1. Reset state and hierarchical 32x32 1024-level BBO priority encoders.
 *   2. Zero-bubble 1-op/cycle back-to-back hazards on identical order_ref/tick.
 *   3. Two-cycle ITCH 'U' replace chains (inherited side + missing orig_ref).
 *   4. Out-of-range price filtering, unknown-order misses, and saturation.
 *   5. 4-way d-left UltraRAM collisions + full 16-entry Victim CAM stress test.
 *   6. Replay-mode and live-mode (Inflight CAM + self-exclusion) queue tracking.
 *   7. Single-cycle mid-simulation reset invalidation via URAM epoch tags.
 */

module tb_spread_tracker;
  import hft_pkg::*;

  logic                  clk;
  logic                  rst_n;
  logic                  cfg_replay_mode;
  itch_event_t           itch_evt;
  logic                  order_sent_valid;
  side_e                 order_sent_side;
  logic [PRICE_BITS-1:0] order_sent_price_idx;
  logic [31:0]           order_sent_shares;
  ouch_rx_evt_t          ouch_rx;
  logic                  order_clear;
  logic [PRICE_BITS-1:0] query_price_idx;
  bbo_queue_t            bbo;
  exec_flow_t            exec_flow;

  /* Secondary small-table instance (4 ways x 4 rows + 16 VCAM = 32 max orders). */
  itch_event_t           sm_itch_evt;
  bbo_queue_t            sm_bbo;
  exec_flow_t            sm_exec_flow;

  int unsigned           checks_run;

  spread_tracker #(
    .HASH_IDX_W (12)
  ) dut (
    .clk                    (clk),
    .rst_n                  (rst_n),
    .cfg_replay_mode_i      (cfg_replay_mode),
    .itch_evt_i             (itch_evt),
    .order_sent_valid_i     (order_sent_valid),
    .order_sent_side_i      (order_sent_side),
    .order_sent_price_idx_i (order_sent_price_idx),
    .order_sent_shares_i    (order_sent_shares),
    .ouch_rx_i              (ouch_rx),
    .order_clear_i          (order_clear),
    .query_price_idx_i      (query_price_idx),
    .bbo_o                  (bbo),
    .exec_flow_o            (exec_flow)
  );

  spread_tracker #(
    .HASH_IDX_W (2)
  ) dut_small (
    .clk                    (clk),
    .rst_n                  (rst_n),
    .cfg_replay_mode_i      (1'b1),
    .itch_evt_i             (sm_itch_evt),
    .order_sent_valid_i     (1'b0),
    .order_sent_side_i      (SIDE_BID),
    .order_sent_price_idx_i (10'd0),
    .order_sent_shares_i    (32'd0),
    .ouch_rx_i              ('0),
    .order_clear_i          (1'b0),
    .query_price_idx_i      (10'd100),
    .bbo_o                  (sm_bbo),
    .exec_flow_o            (sm_exec_flow)
  );

  initial begin
    clk = 1'b0;
    forever #3.2 clk = ~clk;
  end

  /* Fail immediately with context if a boolean condition is false. */
  task automatic check_cond(input logic cond, input string msg);
    checks_run++;
    if (!cond) begin
      $display("FAIL [%0t]: %s", $time, msg);
      $fatal(1, "Verification failed: %s", msg);
    end
  endtask

  /* Check equality of two 32-bit unsigned values with diagnostic output on mismatch. */
  task automatic check_eq32(
    input logic [31:0] actual,
    input logic [31:0] expected,
    input string       label
  );
    checks_run++;
    if (actual !== expected) begin
      $display("FAIL [%0t] %s: got %0d (0x%08x), expected %0d (0x%08x)",
               $time, label, actual, actual, expected, expected);
      $fatal(1, "Mismatch on %s", label);
    end
  endtask

  /* Build an itch_event_t struct for driving stimulus cleanly. */
  function automatic itch_event_t make_itch_evt(
    input itch_op_e              op,
    input logic [63:0]           order_ref,
    input side_e                 side,
    input logic [PRICE_BITS-1:0] price_idx,
    input logic                  in_range,
    input logic [31:0]           shares,
    input logic                  printable,
    input logic [47:0]           ts_ns
  );
    itch_event_t evt;
    evt.valid          = (op != ITCH_OP_NONE);
    evt.op             = op;
    evt.order_ref      = order_ref;
    evt.side           = side;
    evt.price          = idx_to_price(price_idx, DEFAULT_BASE_PX);
    evt.price_idx      = price_idx;
    evt.price_in_range = in_range;
    evt.shares         = shares;
    evt.printable      = printable;
    evt.timestamp_ns   = ts_ns;
    return evt;
  endfunction

  /* Clear all testbench stimulus inputs to idle defaults. */
  task automatic clear_inputs();
    itch_evt             = '0;
    sm_itch_evt          = '0;
    order_sent_valid     = 1'b0;
    order_sent_side      = SIDE_BID;
    order_sent_price_idx = 10'd0;
    order_sent_shares    = 32'd0;
    ouch_rx              = '0;
    order_clear          = 1'b0;
  endtask

  /* Pulse synchronous active-low reset and align to negedge clk. */
  task automatic pulse_reset();
    @(negedge clk);
    rst_n = 1'b0;
    clear_inputs();
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
  endtask

  /* Drive one ITCH event for 1 cycle and advance 1 idle cycle so Stage 1 commits. */
  task automatic send_itch_and_wait(input itch_event_t evt);
    itch_evt = evt;
    @(negedge clk);
    itch_evt = '0;
    @(negedge clk);
  endtask

  /* Verify post-reset empty book state and hierarchical BBO priority boundaries. */
  task automatic test_hierarchical_bbo_and_query();
    check_cond(!bbo.bid_valid && !bbo.ask_valid, "Empty book after reset");
    check_eq32(bbo.best_bid_shares, 32'd0, "Reset best_bid_shares");
    check_eq32(bbo.best_ask_shares, 32'd0, "Reset best_ask_shares");
    check_cond(!exec_flow.valid, "Reset exec_flow idle");

    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd1, SIDE_BID, 10'd0,    1'b1, 32'd100, 1'b0, 48'd10));
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd2, SIDE_BID, 10'd31,   1'b1, 32'd200, 1'b0, 48'd20));
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd3, SIDE_BID, 10'd512,  1'b1, 32'd300, 1'b0, 48'd30));
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd4, SIDE_BID, 10'd1023, 1'b1, 32'd400, 1'b0, 48'd40));

    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd5, SIDE_ASK, 10'd1023, 1'b1, 32'd150, 1'b0, 48'd50));
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd6, SIDE_ASK, 10'd992,  1'b1, 32'd250, 1'b0, 48'd60));
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd7, SIDE_ASK, 10'd32,   1'b1, 32'd350, 1'b0, 48'd70));
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd8, SIDE_ASK, 10'd0,    1'b1, 32'd450, 1'b0, 48'd80));

    check_cond(bbo.bid_valid && bbo.best_bid_idx == 10'd1023, "Highest bid is 1023");
    check_eq32(bbo.best_bid_shares, 32'd400, "Best bid 1023 shares");
    check_cond(bbo.ask_valid && bbo.best_ask_idx == 10'd0, "Lowest ask is 0");
    check_eq32(bbo.best_ask_shares, 32'd450, "Best ask 0 shares");

    query_price_idx = 10'd512;
    #1;
    check_eq32(bbo.queried_bid_shares, 32'd300, "O(1) queried bid @ 512");
    query_price_idx = 10'd32;
    #1;
    check_eq32(bbo.queried_ask_shares, 32'd350, "O(1) queried ask @ 32");

    send_itch_and_wait(make_itch_evt(ITCH_OP_DELETE, 64'd4, SIDE_BID, 10'd0, 1'b0, 32'd0, 1'b0, 48'd90));
    check_cond(bbo.best_bid_idx == 10'd512 && bbo.best_bid_shares == 32'd300, "Bid falls back to 512");
    send_itch_and_wait(make_itch_evt(ITCH_OP_DELETE, 64'd8, SIDE_ASK, 10'd0, 1'b0, 32'd0, 1'b0, 48'd95));
    check_cond(bbo.best_ask_idx == 10'd32 && bbo.best_ask_shares == 32'd350, "Ask advances to 32");

    pulse_reset();
  endtask

  /* Stream zero-bubble 1-op/cycle hazards on the exact same order_ref and tick. */
  task automatic test_back_to_back_pipeline_hazards();
    itch_evt = make_itch_evt(ITCH_OP_ADD,    64'd5001, SIDE_ASK, 10'd400, 1'b1, 32'd300, 1'b0, 48'h100);
    @(negedge clk);
    itch_evt = make_itch_evt(ITCH_OP_EXEC,   64'd5001, SIDE_BID, 10'd0,   1'b0, 32'd120, 1'b1, 48'h200);
    @(negedge clk);
    check_eq32(bbo.best_ask_shares, 32'd300, "Cycle+2 ADD committed");
    itch_evt = make_itch_evt(ITCH_OP_CANCEL, 64'd5001, SIDE_BID, 10'd0,   1'b0, 32'd80,  1'b0, 48'h300);
    @(negedge clk);
    check_cond(exec_flow.valid && exec_flow.resting_side == SIDE_ASK && exec_flow.printable,
               "First EXEC flow pulse");
    check_eq32(exec_flow.shares, 32'd120, "First EXEC shares");
    check_cond(exec_flow.timestamp_ns == 48'h200, "First EXEC timestamp");
    check_eq32(bbo.best_ask_shares, 32'd180, "Depth after first EXEC");

    /* Over-execute 250 shares when only 100 remain, followed immediately by a stale EXEC. */
    itch_evt = make_itch_evt(ITCH_OP_EXEC,   64'd5001, SIDE_BID, 10'd0,   1'b0, 32'd250, 1'b0, 48'h400);
    @(negedge clk);
    check_cond(!exec_flow.valid, "No exec_flow on CANCEL");
    check_eq32(bbo.best_ask_shares, 32'd100, "Depth after CANCEL");

    itch_evt = make_itch_evt(ITCH_OP_EXEC,   64'd5001, SIDE_BID, 10'd0,   1'b0, 32'd50,  1'b1, 48'h500);
    @(negedge clk);
    itch_evt = '0;
    check_cond(exec_flow.valid && !exec_flow.printable && exec_flow.resting_side == SIDE_ASK,
               "Clamped EXEC flow pulse");
    check_eq32(exec_flow.shares, 32'd100, "Clamped EXEC actual_executed_shares");
    check_cond(!bbo.ask_valid && bbo.best_ask_shares == 32'd0, "Ask level cleared to 0");

    @(negedge clk);
    check_cond(!exec_flow.valid, "Stale EXEC after full fill safely misses");
    check_cond(!bbo.ask_valid && bbo.best_ask_shares == 32'd0, "No underflow on stale EXEC");
  endtask

  /* Verify back-to-back two-cycle ITCH 'U' replace chains and missing orig_ref handling. */
  task automatic test_replace_chains_and_bounds();
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd7000, SIDE_ASK, 10'd600, 1'b1, 32'd250, 1'b0, 48'd1));

    /* Back-to-back REPLACE_DEL -> REPLACE_ADD -> REPLACE_DEL -> REPLACE_ADD (0 idle cycles). */
    itch_evt = make_itch_evt(ITCH_OP_REPLACE_DEL, 64'd7000, SIDE_BID, 10'd0,   1'b0, 32'd0,   1'b0, 48'd2);
    @(negedge clk);
    itch_evt = make_itch_evt(ITCH_OP_REPLACE_ADD, 64'd7001, SIDE_BID, 10'd595, 1'b1, 32'd400, 1'b0, 48'd2);
    @(negedge clk);
    itch_evt = make_itch_evt(ITCH_OP_REPLACE_DEL, 64'd7001, SIDE_BID, 10'd0,   1'b0, 32'd0,   1'b0, 48'd3);
    @(negedge clk);
    itch_evt = make_itch_evt(ITCH_OP_REPLACE_ADD, 64'd7002, SIDE_BID, 10'd590, 1'b1, 32'd175, 1'b0, 48'd3);
    @(negedge clk);
    itch_evt = '0;
    @(negedge clk);

    check_cond(bbo.ask_valid && bbo.best_ask_idx == 10'd590, "Replaced order inherited SIDE_ASK @ 590");
    check_eq32(bbo.best_ask_shares, 32'd175, "Replaced order shares");
    check_cond(!bbo.bid_valid, "SIDE_BID stayed empty despite evt.side=BID on REPLACE_ADD");

    /* Missing orig_ref on REPLACE_DEL + out-of-range ADD + TRADE_P must not mutate book. */
    itch_evt = make_itch_evt(ITCH_OP_REPLACE_DEL, 64'd9999, SIDE_BID, 10'd0,   1'b0, 32'd0,   1'b0, 48'd4);
    @(negedge clk);
    itch_evt = make_itch_evt(ITCH_OP_REPLACE_ADD, 64'd9998, SIDE_BID, 10'd500, 1'b1, 32'd900, 1'b0, 48'd4);
    @(negedge clk);
    itch_evt = make_itch_evt(ITCH_OP_ADD,         64'd9997, SIDE_BID, 10'd500, 1'b0, 32'd900, 1'b0, 48'd5);
    @(negedge clk);
    itch_evt = make_itch_evt(ITCH_OP_TRADE_P,     64'd0,    SIDE_BID, 10'd590, 1'b1, 32'd50,  1'b1, 48'd6);
    @(negedge clk);
    itch_evt = '0;
    @(negedge clk);

    check_cond(!bbo.bid_valid, "Out-of-range ADD and missed REPLACE_ADD skipped");
    check_eq32(bbo.best_ask_shares, 32'd175, "TRADE_P leaves displayed book intact");

    pulse_reset();
  endtask

  /* Fill all 16 URAM slots + all 16 Victim CAM slots in dut_small back-to-back. */
  task automatic test_collisions_and_victim_cam();
    for (int i = 0; i < 32; i++) begin
      sm_itch_evt = make_itch_evt(ITCH_OP_ADD, 64'(1024 + i), SIDE_BID, 10'd100, 1'b1, 32'd10, 1'b0, 48'(i));
      @(negedge clk);
    end
    /* 33rd order exceeds 16 URAM + 16 VCAM capacity and must safely skip without corrupting depth. */
    sm_itch_evt = make_itch_evt(ITCH_OP_ADD, 64'd999999, SIDE_BID, 10'd100, 1'b1, 32'd10, 1'b0, 48'd33);
    @(negedge clk);
    sm_itch_evt = '0;
    @(negedge clk);

    check_eq32(sm_bbo.best_bid_shares, 32'd320, "All 16 URAM + 16 Victim CAM slots populated");

    /* Partially execute 2 shares and cancel 2 shares from all 32 orders at 1 op/cycle. */
    for (int i = 0; i < 32; i++) begin
      sm_itch_evt = make_itch_evt(ITCH_OP_EXEC, 64'(1024 + i), SIDE_BID, 10'd0, 1'b0, 32'd2, 1'b1, 48'(i));
      @(negedge clk);
    end
    check_cond(sm_exec_flow.valid && sm_exec_flow.shares == 32'd2, "VCAM/URAM EXEC flow pulse");
    for (int i = 0; i < 32; i++) begin
      sm_itch_evt = make_itch_evt(ITCH_OP_CANCEL, 64'(1024 + i), SIDE_BID, 10'd0, 1'b0, 32'd2, 1'b0, 48'(i));
      @(negedge clk);
    end
    sm_itch_evt = '0;
    @(negedge clk);
    check_eq32(sm_bbo.best_bid_shares, 32'd192, "Partial exec+cancel across URAM + Victim CAM");

    /* Delete all 32 orders at 1 op/cycle and verify exact return to zero. */
    for (int i = 0; i < 32; i++) begin
      sm_itch_evt = make_itch_evt(ITCH_OP_DELETE, 64'(1024 + i), SIDE_BID, 10'd0, 1'b0, 32'd0, 1'b0, 48'(i));
      @(negedge clk);
    end
    sm_itch_evt = '0;
    @(negedge clk);
    check_cond(!sm_bbo.bid_valid && sm_bbo.best_bid_shares == 32'd0, "All 32 URAM+VCAM orders deleted cleanly");
  endtask

  /* Verify generation-tagged queue position tracking in replay mode (cfg_replay_mode_i=1). */
  task automatic test_replay_queue_position();
    cfg_replay_mode = 1'b1;
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd10, SIDE_BID, 10'd500, 1'b1, 32'd150, 1'b0, 48'd1));
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd11, SIDE_BID, 10'd500, 1'b1, 32'd100, 1'b0, 48'd2));

    order_sent_valid     = 1'b1;
    order_sent_side      = SIDE_BID;
    order_sent_price_idx = 10'd500;
    order_sent_shares    = 32'd100;
    @(negedge clk);
    order_sent_valid     = 1'b0;

    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd12, SIDE_BID, 10'd500, 1'b1, 32'd50, 1'b0, 48'd3));

    ouch_rx.valid     = 1'b1;
    ouch_rx.evt       = OUCH_EVT_ACCEPTED;
    ouch_rx.order_ref = 64'd88888;
    @(negedge clk);
    ouch_rx = '0;

    check_cond(bbo.my_order_active && bbo.my_order_side == SIDE_BID && bbo.my_order_idx == 10'd500,
               "Replay order active");
    check_eq32(bbo.my_shares_before, 32'd300, "Replay snapshot my_shares_before");
    check_eq32(bbo.my_shares_after,  32'd0,   "Replay snapshot my_shares_after");

    /* External arrival joins behind us; older order replaced moves from before -> after. */
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd13, SIDE_BID, 10'd500, 1'b1, 32'd200, 1'b0, 48'd4));
    check_eq32(bbo.my_shares_after, 32'd200, "External ADD joins my_shares_after");

    itch_evt = make_itch_evt(ITCH_OP_REPLACE_DEL, 64'd10, SIDE_BID, 10'd0,   1'b0, 32'd0,   1'b0, 48'd5);
    @(negedge clk);
    itch_evt = make_itch_evt(ITCH_OP_REPLACE_ADD, 64'd14, SIDE_ASK, 10'd500, 1'b1, 32'd180, 1'b0, 48'd5);
    @(negedge clk);
    itch_evt = '0;
    @(negedge clk);
    check_eq32(bbo.my_shares_before, 32'd150, "Older REPLACE_DEL decrements my_shares_before");
    check_eq32(bbo.my_shares_after,  32'd380, "New REPLACE_ADD increments my_shares_after");

    send_itch_and_wait(make_itch_evt(ITCH_OP_CANCEL, 64'd13, SIDE_BID, 10'd0, 1'b0, 32'd80, 1'b0, 48'd6));
    check_eq32(bbo.my_shares_after, 32'd300, "Newer gen CANCEL decrements my_shares_after");

    order_clear = 1'b1;
    @(negedge clk);
    order_clear = 1'b0;
    check_cond(!bbo.my_order_active, "order_clear_i clears my_order_active");

    pulse_reset();
  endtask

  /* Verify live-mode 16-entry Inflight CAM matching and late self-order exclusion. */
  task automatic test_live_inflight_cam_and_self_order();
    cfg_replay_mode = 1'b0;
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD, 64'd800, SIDE_ASK, 10'd520, 1'b1, 32'd200, 1'b0, 48'd1));

    order_sent_valid     = 1'b1;
    order_sent_side      = SIDE_ASK;
    order_sent_price_idx = 10'd520;
    order_sent_shares    = 32'd100;
    @(negedge clk);
    order_sent_valid     = 1'b0;

    /* Arrivals while OUCH accept is in flight: 801 (ahead), 802 (ours!), 803 & 804 (behind). */
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD,    64'd801, SIDE_ASK, 10'd520, 1'b1, 32'd70,  1'b0, 48'd2));
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD,    64'd802, SIDE_ASK, 10'd520, 1'b1, 32'd100, 1'b0, 48'd3));
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD,    64'd803, SIDE_ASK, 10'd520, 1'b1, 32'd130, 1'b0, 48'd4));
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD,    64'd804, SIDE_ASK, 10'd520, 1'b1, 32'd60,  1'b0, 48'd5));
    send_itch_and_wait(make_itch_evt(ITCH_OP_CANCEL, 64'd800, SIDE_ASK, 10'd0,   1'b0, 32'd50,  1'b0, 48'd6));
    send_itch_and_wait(make_itch_evt(ITCH_OP_CANCEL, 64'd803, SIDE_ASK, 10'd0,   1'b0, 32'd30,  1'b0, 48'd7));

    ouch_rx.valid     = 1'b1;
    ouch_rx.evt       = OUCH_EVT_ACCEPTED;
    ouch_rx.order_ref = 64'd802;
    @(negedge clk);
    ouch_rx = '0;

    check_eq32(bbo.my_shares_before, 32'd220, "Inflight CAM depth ahead of entry k (150+70)");
    check_eq32(bbo.my_shares_after,  32'd160, "Inflight CAM sum after entry k (100+60)");

    /* Deleting post-k inflight order 804 must decrement my_shares_after, not my_shares_before. */
    send_itch_and_wait(make_itch_evt(ITCH_OP_DELETE, 64'd804, SIDE_ASK, 10'd0, 1'b0, 32'd0, 1'b0, 48'd8));
    check_eq32(bbo.my_shares_before, 32'd220, "my_shares_before unchanged on post-k delete");
    check_eq32(bbo.my_shares_after,  32'd100, "my_shares_after decremented on post-k delete");

    /* Now test OUCH accept arriving BEFORE our own order_ref appears on ITCH ADD. */
    ouch_rx.valid = 1'b1;
    ouch_rx.evt   = OUCH_EVT_CANCELED;
    @(negedge clk);
    ouch_rx = '0;
    check_cond(!bbo.my_order_active, "OUCH_EVT_CANCELED clears my_order_active");

    order_sent_valid     = 1'b1;
    order_sent_side      = SIDE_ASK;
    order_sent_price_idx = 10'd520;
    order_sent_shares    = 32'd100;
    @(negedge clk);
    order_sent_valid     = 1'b0;

    ouch_rx.valid     = 1'b1;
    ouch_rx.evt       = OUCH_EVT_ACCEPTED;
    ouch_rx.order_ref = 64'd899;
    @(negedge clk);
    ouch_rx = '0;

    check_eq32(bbo.my_shares_after, 32'd0, "Initial my_shares_after=0 when OUCH beats ITCH");
    send_itch_and_wait(make_itch_evt(ITCH_OP_ADD,    64'd899, SIDE_ASK, 10'd520, 1'b1, 32'd100, 1'b0, 48'd9));
    check_eq32(bbo.my_shares_after, 32'd0, "Self ITCH ADD excluded from my_shares_after");
    send_itch_and_wait(make_itch_evt(ITCH_OP_DELETE, 64'd899, SIDE_ASK, 10'd0,   1'b0, 32'd0,   1'b0, 48'd10));
    check_eq32(bbo.my_shares_before, 32'd420, "Self ITCH DELETE excluded from my_shares_before");
  endtask

  /* Verify 1-cycle URAM invalidation across mid-simulation reset and 1,000-order load. */
  task automatic test_mid_sim_reset_and_scale();
    pulse_reset();

    /* Old order_ref 801 from before reset must miss cleanly. */
    send_itch_and_wait(make_itch_evt(ITCH_OP_EXEC, 64'd801, SIDE_ASK, 10'd0, 1'b0, 32'd50, 1'b1, 48'd11));
    check_cond(!exec_flow.valid && !bbo.ask_valid, "Pre-reset URAM entries invalidated by epoch");

    /* Stream 1,000 distinct orders at 1 op/cycle with 0 bubbles. */
    for (int i = 1; i <= 1000; i++) begin
      itch_evt = make_itch_evt(ITCH_OP_ADD, 64'(100_000 + i), SIDE_BID, 10'(i % 500), 1'b1, 32'd10, 1'b0, 48'(i));
      @(negedge clk);
    end
    itch_evt = '0;
    @(negedge clk);

    check_cond(bbo.bid_valid && bbo.best_bid_idx == 10'd499, "1,000 streamed orders best_bid_idx=499");
    check_eq32(bbo.best_bid_shares, 32'd20, "2 orders per tick * 10 shares = 20 shares");
  endtask

  initial begin
    checks_run      = 0;
    cfg_replay_mode = 1'b1;
    query_price_idx = 10'd0;
    rst_n           = 1'b0;
    clear_inputs();

    pulse_reset();
    test_hierarchical_bbo_and_query();
    test_back_to_back_pipeline_hazards();
    test_replace_chains_and_bounds();
    test_collisions_and_victim_cam();
    test_replay_queue_position();
    test_live_inflight_cam_and_self_order();
    test_mid_sim_reset_and_scale();

    $display("PASS: tb_spread_tracker completed all %0d checks with 0 errors.", checks_run);
    $finish;
  end

  wire _unused_tb_ok = &{1'b0, sm_bbo, sm_exec_flow};

endmodule
