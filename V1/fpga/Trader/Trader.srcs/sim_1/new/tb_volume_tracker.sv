`timescale 1ns / 1ps
/*
 * Self-checking unit testbench and cycle-accurate golden scoreboard for
 * volumeDerivativeTracker (16-bucket ITCH timestamp ring buffer & derivatives).
 */

module tb_volume_tracker;
  import hft_pkg::*;

  localparam int unsigned BUCKET_SHIFT = 16;

  logic        clk;
  logic        rst_n;
  itch_event_t itch_evt_i;
  exec_flow_t  exec_flow_i;
  bbo_queue_t  bbo_i;
  vol_signal_t vol_sig_o;

  /* Golden reference state mirroring the specification. */
  logic        ref_seen_ts;
  logic [31:0] ref_last_bt;
  logic [31:0] ref_buy  [16];
  logic [31:0] ref_sell [16];
  vol_signal_t ref_sig;
  int unsigned checks_run;

  volumeDerivativeTracker #(
    .BUCKET_SHIFT(BUCKET_SHIFT)
  ) dut (
    .clk        (clk),
    .rst_n      (rst_n),
    .itch_evt_i (itch_evt_i),
    .exec_flow_i(exec_flow_i),
    .bbo_i      (bbo_i),
    .vol_sig_o  (vol_sig_o)
  );

  initial begin
    clk = 1'b0;
    forever #3.2 clk = ~clk; // 156.25 MHz (6.4 ns period)
  end

  /* Convert a 32-bit bucket index and intra-bucket offset into a 48-bit ITCH timestamp. */
  function automatic logic [47:0] make_ts(input logic [31:0] bkt, input logic [15:0] sub_ns);
    return (48'(bkt) << BUCKET_SHIFT) | 48'(sub_ns);
  endfunction

  /* Build a BBO struct with only the valid flags and best tick indices needed here. */
  function automatic bbo_queue_t make_bbo(
    input logic                  bid_val,
    input logic [PRICE_BITS-1:0] bid_idx,
    input logic                  ask_val,
    input logic [PRICE_BITS-1:0] ask_idx
  );
    bbo_queue_t b;
    b              = '0;
    b.bid_valid    = bid_val;
    b.best_bid_idx = bid_idx;
    b.ask_valid    = ask_val;
    b.best_ask_idx = ask_idx;
    return b;
  endfunction

  /* Build an ITCH event stimulus packet. */
  function automatic itch_event_t make_itch(
    input logic                  valid,
    input itch_op_e              op,
    input side_e                 side,
    input logic [PRICE_BITS-1:0] price_idx,
    input logic                  in_range,
    input logic [31:0]           shares,
    input logic                  printable,
    input logic [47:0]           ts_ns
  );
    itch_event_t e;
    e                = '0;
    e.valid          = valid;
    e.op             = op;
    e.side           = side;
    e.price_idx      = price_idx;
    e.price_in_range = in_range;
    e.shares         = shares;
    e.printable      = printable;
    e.timestamp_ns   = ts_ns;
    return e;
  endfunction

  /* Build an execution flow stimulus packet from spread_tracker. */
  function automatic exec_flow_t make_exec(
    input logic        valid,
    input side_e       resting_side,
    input logic [31:0] shares,
    input logic        printable,
    input logic [47:0] ts_ns
  );
    exec_flow_t x;
    x              = '0;
    x.valid        = valid;
    x.resting_side = resting_side;
    x.shares       = shares;
    x.printable    = printable;
    x.timestamp_ns = ts_ns;
    return x;
  endfunction

  /* Reset the golden reference model state to match hardware reset. */
  function automatic void ref_reset();
    ref_seen_ts = 1'b0;
    ref_last_bt = 32'd0;
    for (int i = 0; i < 16; i++) begin
      ref_buy[i]  = 32'd0;
      ref_sell[i] = 32'd0;
    end
    ref_sig = '0;
  endfunction

  /* Recompute golden output signals from the 16 reference buckets and ref_last_bt. */
  function automatic void ref_recompute_outputs();
    logic [3:0]  c_idx;
    logic [31:0] r_buy, p_buy, r_sell, p_sell;
    logic [31:0] tot_buy, tot_sell;

    c_idx    = ref_last_bt[3:0];
    r_buy    = 32'd0;
    p_buy    = 32'd0;
    r_sell   = 32'd0;
    p_sell   = 32'd0;
    tot_buy  = 32'd0;
    tot_sell = 32'd0;

    for (int k = 0; k < 4; k++) begin
      r_buy  = r_buy  + ref_buy[4'(c_idx - 4'(k))];
      r_sell = r_sell + ref_sell[4'(c_idx - 4'(k))];
      p_buy  = p_buy  + ref_buy[4'(c_idx - 4'd4 - 4'(k))];
      p_sell = p_sell + ref_sell[4'(c_idx - 4'd4 - 4'(k))];
    end

    for (int i = 0; i < 16; i++) begin
      tot_buy  = tot_buy  + ref_buy[i];
      tot_sell = tot_sell + ref_sell[i];
    end

    ref_sig.dv_buy           = signed'(r_buy) - signed'(p_buy);
    ref_sig.dv_sell          = signed'(r_sell) - signed'(p_sell);
    ref_sig.net_flow         = signed'(r_buy) - signed'(r_sell);
    ref_sig.rolling_buy_vol  = tot_buy;
    ref_sig.rolling_sell_vol = tot_sell;
  endfunction

  /* Classify an ITCH 'P' event in the golden model using the specification rules. */
  function automatic logic ref_classify_p(
    input logic                  in_range,
    input logic [PRICE_BITS-1:0] price_idx,
    input side_e                 evt_side,
    input logic                  bid_val,
    input logic [PRICE_BITS-1:0] best_bid,
    input logic                  ask_val,
    input logic [PRICE_BITS-1:0] best_ask
  );
    logic [PRICE_BITS:0] px2;
    logic [PRICE_BITS:0] mid2;
    px2  = {1'b0, price_idx} << 1;
    mid2 = {1'b0, best_bid} + {1'b0, best_ask};

    if (ask_val && in_range && (price_idx >= best_ask)) begin
      return 1'b1;
    end else if (bid_val && in_range && (price_idx <= best_bid)) begin
      return 1'b0;
    end else if (bid_val && ask_val && in_range) begin
      return (px2 >= mid2);
    end else begin
      return (evt_side == SIDE_BID);
    end
  endfunction

  /* Advance golden bucket time and clear expired buckets when valid timestamps arrive. */
  function automatic void ref_advance_time(
    input logic        ex_val,
    input logic [31:0] ex_bt,
    input logic        ev_val,
    input logic [31:0] ev_bt
  );
    logic [31:0] cand_bt, delta;
    logic [3:0]  clr_idx;

    if (!ex_val && !ev_val) begin
      return;
    end
    cand_bt = (ex_val && ev_val) ? ((ev_bt >= ex_bt) ? ev_bt : ex_bt) :
              (ex_val ? ex_bt : ev_bt);

    if (!ref_seen_ts) begin
      for (int i = 0; i < 16; i++) begin
        ref_buy[i]  = 32'd0;
        ref_sell[i] = 32'd0;
      end
      ref_last_bt = cand_bt;
      ref_seen_ts = 1'b1;
    end else if (cand_bt > ref_last_bt) begin
      delta = cand_bt - ref_last_bt;
      if (delta >= 32'd16) begin
        for (int i = 0; i < 16; i++) begin
          ref_buy[i]  = 32'd0;
          ref_sell[i] = 32'd0;
        end
      end else begin
        for (int unsigned d = 1; d <= delta; d++) begin
          clr_idx           = 4'(ref_last_bt[3:0] + 4'(d));
          ref_buy[clr_idx]  = 32'd0;
          ref_sell[clr_idx] = 32'd0;
        end
      end
      ref_last_bt = cand_bt;
    end
  endfunction

  /* Advance the golden reference model by one clock cycle for the given inputs. */
  function automatic void ref_step(
    input itch_event_t ev,
    input exec_flow_t  ex,
    input bbo_queue_t  bbo
  );
    logic [31:0] ex_bt, ev_bt;
    logic        unused_ref;

    unused_ref = &{1'b0, ev.order_ref, ev.price, bbo.best_bid_shares, bbo.best_ask_shares,
                   bbo.my_order_active, bbo.my_order_side, bbo.my_order_idx,
                   bbo.my_shares_before, bbo.my_shares_after,
                   bbo.queried_bid_shares, bbo.queried_ask_shares};
    if (unused_ref) begin
    end

    ex_bt = 32'(ex.timestamp_ns >> BUCKET_SHIFT);
    ev_bt = 32'(ev.timestamp_ns >> BUCKET_SHIFT);
    ref_advance_time(ex.valid, ex_bt, ev.valid, ev_bt);

    if (ex.valid && ex.printable && ((ref_last_bt - ex_bt) < 32'd16)) begin
      if (ex.resting_side == SIDE_ASK) begin
        ref_buy[ex_bt[3:0]] = ref_buy[ex_bt[3:0]] + ex.shares;
      end else begin
        ref_sell[ex_bt[3:0]] = ref_sell[ex_bt[3:0]] + ex.shares;
      end
    end

    if (ev.valid && (ev.op == ITCH_OP_TRADE_P) && ev.printable &&
        ((ref_last_bt - ev_bt) < 32'd16)) begin
      if (ref_classify_p(ev.price_in_range, ev.price_idx, ev.side,
                         bbo.bid_valid, bbo.best_bid_idx, bbo.ask_valid, bbo.best_ask_idx)) begin
        ref_buy[ev_bt[3:0]] = ref_buy[ev_bt[3:0]] + ev.shares;
      end else begin
        ref_sell[ev_bt[3:0]] = ref_sell[ev_bt[3:0]] + ev.shares;
      end
    end

    ref_recompute_outputs();
  endfunction

  /* Verify that DUT outputs match both the golden model and expected 1-cycle latency. */
  task automatic step_and_check(
    input itch_event_t ev,
    input exec_flow_t  ex,
    input bbo_queue_t  bbo,
    input string       ctx
  );
    vol_signal_t prev_expected;
    prev_expected = ref_sig;

    @(negedge clk);
    itch_evt_i  = ev;
    exec_flow_i = ex;
    bbo_i       = bbo;
    #0.5;

    // Output must remain purely registered from flip-flops (no 0-cycle feedthrough).
    if (vol_sig_o !== prev_expected) begin
      $fatal(1, "[FAIL] %s: combinational feedthrough before posedge! got=%p exp=%p",
             ctx, vol_sig_o, prev_expected);
    end

    ref_step(ev, ex, bbo);
    @(posedge clk);
    #0.2;

    if (vol_sig_o !== ref_sig) begin
      $fatal(1,
             "[FAIL] %s: mismatch! got={dv_b:%0d dv_s:%0d net:%0d rb:%0d rs:%0d} exp={dv_b:%0d dv_s:%0d net:%0d rb:%0d rs:%0d}",
             ctx,
             vol_sig_o.dv_buy, vol_sig_o.dv_sell, vol_sig_o.net_flow,
             vol_sig_o.rolling_buy_vol, vol_sig_o.rolling_sell_vol,
             ref_sig.dv_buy, ref_sig.dv_sell, ref_sig.net_flow,
             ref_sig.rolling_buy_vol, ref_sig.rolling_sell_vol);
    end
    checks_run++;
  endtask

  /* Assert explicit expected signal values at a named milestone. */
  function automatic void expect_exact(
    input logic signed [31:0] exp_dv_buy,
    input logic signed [31:0] exp_dv_sell,
    input logic signed [31:0] exp_net_flow,
    input logic [31:0]        exp_roll_buy,
    input logic [31:0]        exp_roll_sell,
    input string              label
  );
    if ((vol_sig_o.dv_buy !== exp_dv_buy) ||
        (vol_sig_o.dv_sell !== exp_dv_sell) ||
        (vol_sig_o.net_flow !== exp_net_flow) ||
        (vol_sig_o.rolling_buy_vol !== exp_roll_buy) ||
        (vol_sig_o.rolling_sell_vol !== exp_roll_sell)) begin
      $fatal(1,
             "[FAIL] %s: got={dv_b:%0d dv_s:%0d net:%0d rb:%0d rs:%0d} exp={dv_b:%0d dv_s:%0d net:%0d rb:%0d rs:%0d}",
             label,
             vol_sig_o.dv_buy, vol_sig_o.dv_sell, vol_sig_o.net_flow,
             vol_sig_o.rolling_buy_vol, vol_sig_o.rolling_sell_vol,
             exp_dv_buy, exp_dv_sell, exp_net_flow, exp_roll_buy, exp_roll_sell);
    end
  endfunction

  /* Pulse asynchronous active-low reset and verify clean zero state. */
  task automatic apply_reset();
    rst_n       = 1'b0;
    itch_evt_i  = '0;
    exec_flow_i = '0;
    bbo_i       = '0;
    ref_reset();
    repeat (3) @(posedge clk);
    #0.2;
    expect_exact(32'sd0, 32'sd0, 32'sd0, 32'd0, 32'd0, "post-reset zero check");
    @(negedge clk);
    rst_n = 1'b1;
  endtask

  /* Test 1: Reset, idle payload immunity, and first-event bucket_time == 0 handling. */
  task automatic test_reset_and_zero_ts();
    itch_event_t noisy_idle_ev;
    exec_flow_t  noisy_idle_ex;

    apply_reset();
    noisy_idle_ev = make_itch(1'b0, ITCH_OP_TRADE_P, SIDE_BID, 10'd500, 1'b1, 32'd999, 1'b1, 48'hDEAD_BEEF_0000);
    noisy_idle_ex = make_exec(1'b0, SIDE_ASK, 32'd888, 1'b1, 48'hCAFE_BABE_0000);
    step_and_check(noisy_idle_ev, noisy_idle_ex, make_bbo(1'b1, 10'd100, 1'b1, 10'd102), "idle valid=0");
    expect_exact(32'sd0, 32'sd0, 32'sd0, 32'd0, 32'd0, "idle stays zero");

    // First valid trade at timestamp 0 (!has_seen_ts with bucket_time == 0).
    step_and_check(
      '0,
      make_exec(1'b1, SIDE_ASK, 32'd150, 1'b1, make_ts(32'd0, 16'd42)),
      '0,
      "first event at bucket 0"
    );
    expect_exact(32'sd150, 32'sd0, 32'sd150, 32'd150, 32'd0, "bucket 0 buy=150");
  endtask

  /* Test 2: exec_flow_i classification, printable gating, and book-op timestamp advance. */
  task automatic test_exec_and_printable_gating();
    bbo_queue_t bbo;
    apply_reset();
    bbo = make_bbo(1'b1, 10'd200, 1'b1, 10'd201);

    // Resting ASK hit => aggressive BUY (+250).
    step_and_check('0, make_exec(1'b1, SIDE_ASK, 32'd250, 1'b1, make_ts(32'd10, 16'd0)), bbo, "exec ask->buy");
    expect_exact(32'sd250, 32'sd0, 32'sd250, 32'd250, 32'd0, "exec buy check");

    // Resting BID hit => aggressive SELL (+100).
    step_and_check('0, make_exec(1'b1, SIDE_BID, 32'd100, 1'b1, make_ts(32'd10, 16'd100)), bbo, "exec bid->sell");
    expect_exact(32'sd250, 32'sd100, 32'sd150, 32'd250, 32'd100, "exec sell check");

    // Non-printable 'C' execution (printable=0) must NOT add shares.
    step_and_check('0, make_exec(1'b1, SIDE_ASK, 32'd900, 1'b0, make_ts(32'd10, 16'd200)), bbo, "exec non-printable");
    expect_exact(32'sd250, 32'sd100, 32'sd150, 32'd250, 32'd100, "non-printable exec ignored");

    // Non-printable ITCH_OP_TRADE_P (printable=0) must NOT add shares.
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_BID, 10'd201, 1'b1, 32'd700, 1'b0, make_ts(32'd10, 16'd300)),
      '0, bbo, "trade_p non-printable"
    );
    expect_exact(32'sd250, 32'sd100, 32'sd150, 32'd250, 32'd100, "non-printable trade_p ignored");

    // Book ITCH_OP_ADD advances time by 4 buckets (10 -> 14: bucket 10 enters Prior Window!) without adding trade volume.
    step_and_check(
      make_itch(1'b1, ITCH_OP_ADD, SIDE_BID, 10'd200, 1'b1, 32'd500, 1'b1, make_ts(32'd14, 16'd0)),
      '0, bbo, "book op advances bucket time"
    );
    expect_exact(-32'sd250, -32'sd100, 32'sd0, 32'd250, 32'd100, "bucket 10 shifted into prior window");
  endtask

  /* Test 3: All 4 priority branches of ITCH_OP_TRADE_P classification against BBO. */
  task automatic test_trade_p_classification();
    bbo_queue_t wide_bbo;
    bbo_queue_t ask_only;
    bbo_queue_t bid_only;
    bbo_queue_t empty_bbo;

    apply_reset();
    wide_bbo  = make_bbo(1'b1, 10'd500, 1'b1, 10'd504); // mid = 502
    ask_only  = make_bbo(1'b0, 10'd0,   1'b1, 10'd504);
    bid_only  = make_bbo(1'b1, 10'd500, 1'b0, 10'd0);
    empty_bbo = make_bbo(1'b0, 10'd0,   1'b0, 10'd0);

    // Branch 1: at/above best_ask => BUY (+100).
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_ASK, 10'd504, 1'b1, 32'd100, 1'b1, make_ts(32'd5, 16'd1)),
      '0, wide_bbo, "P at ask -> buy"
    );
    // Branch 2: at/below best_bid => SELL (+60).
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_BID, 10'd500, 1'b1, 32'd60, 1'b1, make_ts(32'd5, 16'd2)),
      '0, wide_bbo, "P at bid -> sell"
    );
    // Branch 3a: exact midpoint (2*502 >= 500+504) => BUY (+40).
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_ASK, 10'd502, 1'b1, 32'd40, 1'b1, make_ts(32'd5, 16'd3)),
      '0, wide_bbo, "P at midpoint -> buy"
    );
    // Branch 3b: inside spread below midpoint (2*501 < 500+504) => SELL (+30).
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_BID, 10'd501, 1'b1, 32'd30, 1'b1, make_ts(32'd5, 16'd4)),
      '0, wide_bbo, "P below midpoint -> sell"
    );
    expect_exact(32'sd140, 32'sd90, 32'sd50, 32'd140, 32'd90, "branches 1-3 totals");

    // Branch 4 fallbacks: out-of-range price, empty BBO, and one-sided BBO open side.
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_BID, 10'd500, 1'b0, 32'd25, 1'b1, make_ts(32'd5, 16'd5)),
      '0, wide_bbo, "P out-of-range fallback buy"
    );
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_ASK, 10'd504, 1'b0, 32'd15, 1'b1, make_ts(32'd5, 16'd6)),
      '0, wide_bbo, "P out-of-range fallback sell"
    );
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_ASK, 10'd500, 1'b1, 32'd10, 1'b1, make_ts(32'd5, 16'd7)),
      '0, ask_only, "P ask-only below ask -> fallback sell"
    );
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_BID, 10'd504, 1'b1, 32'd20, 1'b1, make_ts(32'd5, 16'd8)),
      '0, bid_only, "P bid-only above bid -> fallback buy"
    );
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_ASK, 10'd502, 1'b1, 32'd5, 1'b1, make_ts(32'd5, 16'd9)),
      '0, empty_bbo, "P empty BBO -> fallback sell"
    );
    expect_exact(32'sd185, 32'sd120, 32'sd65, 32'd185, 32'd120, "branch 4 fallback totals");
  endtask

  /* Test 4: Single-bucket stepping across modulo-16 wrap-around and full 16-bucket aging. */
  task automatic test_ring_wrap_and_aging();
    bbo_queue_t bbo;
    apply_reset();
    bbo = make_bbo(1'b1, 10'd100, 1'b1, 10'd101);

    // Inject 400 buy, 100 sell at bucket 14 (near 15->0 wrap boundary).
    step_and_check('0, make_exec(1'b1, SIDE_ASK, 32'd400, 1'b1, make_ts(32'd14, 16'd0)), bbo, "seed bkt 14 buy");
    step_and_check('0, make_exec(1'b1, SIDE_BID, 32'd100, 1'b1, make_ts(32'd14, 16'd1)), bbo, "seed bkt 14 sell");

    // Buckets 15, 16(idx 0), 17(idx 1): bucket 14 stays in Recent Window [curr..curr-3].
    for (int unsigned b = 15; b <= 17; b++) begin
      step_and_check(
        make_itch(1'b1, ITCH_OP_ADD, SIDE_BID, 10'd100, 1'b1, 32'd10, 1'b0, make_ts(b, 16'd0)),
        '0, bbo, "advance recent wrap"
      );
      expect_exact(32'sd400, 32'sd100, 32'sd300, 32'd400, 32'd100, "still in recent across wrap");
    end

    // Buckets 18..21: bucket 14 is now in Prior Window [curr-4..curr-7].
    for (int unsigned b = 18; b <= 21; b++) begin
      step_and_check(
        make_itch(1'b1, ITCH_OP_ADD, SIDE_BID, 10'd100, 1'b1, 32'd10, 1'b0, make_ts(b, 16'd0)),
        '0, bbo, "advance prior wrap"
      );
      expect_exact(-32'sd400, -32'sd100, 32'sd0, 32'd400, 32'd100, "in prior window");
    end

    // Buckets 22..29: bucket 14 is in tail [curr-8..curr-15] (0 derivative, still in rolling 16).
    for (int unsigned b = 22; b <= 29; b++) begin
      step_and_check(
        make_itch(1'b1, ITCH_OP_ADD, SIDE_BID, 10'd100, 1'b1, 32'd10, 1'b0, make_ts(b, 16'd0)),
        '0, bbo, "advance tail"
      );
      expect_exact(32'sd0, 32'sd0, 32'sd0, 32'd400, 32'd100, "in rolling tail");
    end

    // Bucket 30 (14 + 16): bucket 14 expires to 0!
    step_and_check(
      make_itch(1'b1, ITCH_OP_ADD, SIDE_BID, 10'd100, 1'b1, 32'd10, 1'b0, make_ts(32'd30, 16'd0)),
      '0, bbo, "expire bucket 14 at +16"
    );
    expect_exact(32'sd0, 32'sd0, 32'sd0, 32'd0, 32'd0, "fully expired at +16");
  endtask

  /* Test 5: Multi-bucket idle-gap clearing (delta=5 wrap, delta=15, delta=16, delta=500). */
  task automatic test_idle_gap_clearing();
    bbo_queue_t bbo;
    apply_reset();
    bbo = make_bbo(1'b1, 10'd300, 1'b1, 10'd301);

    // Fill buckets 0..15 with 10 shares buy and 5 shares sell each (rolling = 160 buy, 80 sell).
    for (int unsigned b = 0; b < 16; b++) begin
      step_and_check('0, make_exec(1'b1, SIDE_ASK, 32'd10, 1'b1, make_ts(b, 16'd0)), bbo, "fill buy");
      step_and_check('0, make_exec(1'b1, SIDE_BID, 32'd5,  1'b1, make_ts(b, 16'd1)), bbo, "fill sell");
    end
    expect_exact(32'sd0, 32'sd0, 32'sd20, 32'd160, 32'd80, "uniform 16 buckets filled");

    // Jump by delta=5 across wrap (15 -> 20, clearing 0,1,2,3,4) while buying +77 in bucket 20 (idx 4).
    // Recent [4,3,2,1] = 77+0+0+0 = 77 buy, 0 sell; Prior [0,15,14,13] = 0+10+10+10 = 30 buy, 15 sell.
    // Remaining 11 old buckets (5..15) have 110 buy, 55 sell; +77 buy => 187 buy, 55 sell.
    step_and_check('0, make_exec(1'b1, SIDE_ASK, 32'd77, 1'b1, make_ts(32'd20, 16'd0)), bbo, "delta=5 wrap clear+add");
    expect_exact(32'sd47, -32'sd15, 32'sd77, 32'd187, 32'd55, "delta=5 exact check");

    // Jump by delta=15 (20 -> 35): only bucket 20 (77 buy, 0 sell at curr-15) survives, plus +33 sell at 35!
    step_and_check('0, make_exec(1'b1, SIDE_BID, 32'd33, 1'b1, make_ts(32'd35, 16'd0)), bbo, "delta=15 clear+add");
    expect_exact(32'sd0, 32'sd33, -32'sd33, 32'd77, 32'd33, "delta=15 keeps only last_idx");

    // Jump by delta=16 (35 -> 51): ALL 16 buckets cleared in 1 cycle before adding +99 buy!
    step_and_check('0, make_exec(1'b1, SIDE_ASK, 32'd99, 1'b1, make_ts(32'd51, 16'd0)), bbo, "delta=16 clear all");
    expect_exact(32'sd99, 32'sd0, 32'sd99, 32'd99, 32'd0, "delta=16 wipes all prior volume");

    // Jump by delta=500 (51 -> 551): ALL 16 buckets cleared in 1 cycle before adding +42 sell!
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_BID, 10'd300, 1'b1, 32'd42, 1'b1, make_ts(32'd551, 16'd0)),
      '0, bbo, "delta=500 clear all"
    );
    expect_exact(32'sd0, 32'sd42, -32'sd42, 32'd0, 32'd42, "delta=500 wipes all prior volume");
  endtask

  /* Test 6: Simultaneous exec_flow_i + TRADE_P and delayed non-rewinding exec_flow_i. */
  task automatic test_simultaneous_and_monotonic();
    bbo_queue_t bbo;
    apply_reset();
    bbo = make_bbo(1'b1, 10'd400, 1'b1, 10'd402);

    // Same cycle, same bucket 100: exec BUY +120 AND trade_p BUY +80 => +200 buy in 1 cycle.
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_BID, 10'd402, 1'b1, 32'd80, 1'b1, make_ts(32'd100, 16'd10)),
      make_exec(1'b1, SIDE_ASK, 32'd120, 1'b1, make_ts(32'd100, 16'd5)),
      bbo, "simultaneous buy+buy"
    );
    expect_exact(32'sd200, 32'sd0, 32'sd200, 32'd200, 32'd0, "simultaneous buy+buy=200");

    // Same cycle, bucket 101 on itch_evt_i (SELL +50) while delayed exec_flow_i has bucket 100 (BUY +30).
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_ASK, 10'd400, 1'b1, 32'd50, 1'b1, make_ts(32'd101, 16'd2)),
      make_exec(1'b1, SIDE_ASK, 32'd30, 1'b1, make_ts(32'd100, 16'd99)),
      bbo, "simultaneous cross-bucket"
    );
    expect_exact(32'sd230, 32'sd50, 32'sd180, 32'd230, 32'd50, "cross-bucket simultaneous");

    // Advance itch_evt_i to bucket 102, then send delayed exec_flow_i at bucket 101 alone:
    // must NOT rewind last_bucket_time from 102 back to 101!
    step_and_check(
      make_itch(1'b1, ITCH_OP_ADD, SIDE_BID, 10'd400, 1'b1, 32'd10, 1'b0, make_ts(32'd102, 16'd0)),
      '0, bbo, "advance to 102"
    );
    step_and_check(
      '0,
      make_exec(1'b1, SIDE_BID, 32'd25, 1'b1, make_ts(32'd101, 16'd500)),
      bbo, "delayed exec at 101 must not rewind 102"
    );
    // Next event at bucket 102 must see delta=0 (NOT delta=1 clearing bucket 102!).
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_BID, 10'd402, 1'b1, 32'd10, 1'b1, make_ts(32'd102, 16'd9)),
      '0, bbo, "verify 102 was not rewound"
    );
    expect_exact(32'sd240, 32'sd75, 32'sd165, 32'd240, 32'd75, "monotonic non-rewind verified");

    // Jump to bucket 130 (delta=28 >= 16), then send expired delayed exec from bucket 102: ignored!
    step_and_check(
      make_itch(1'b1, ITCH_OP_TRADE_P, SIDE_BID, 10'd402, 1'b1, 32'd60, 1'b1, make_ts(32'd130, 16'd0)),
      '0, bbo, "jump to 130"
    );
    step_and_check(
      '0,
      make_exec(1'b1, SIDE_ASK, 32'd999, 1'b1, make_ts(32'd102, 16'd0)),
      bbo, "expired delayed exec ignored"
    );
    expect_exact(32'sd60, 32'sd0, 32'sd60, 32'd60, 32'd0, "expired delayed exec dropped cleanly");
  endtask

  /* Test 7: 1,000-cycle deterministic LFSR stress test against the golden model. */
  task automatic test_random_stress();
    logic [63:0] lfsr;
    logic [31:0] cur_bt;
    logic [31:0] ex_bt;
    itch_event_t ev;
    exec_flow_t  ex;
    bbo_queue_t  bbo;
    itch_op_e    op_sel;

    apply_reset();
    lfsr   = 64'hA5A5_F00D_1234_5678;
    cur_bt = 32'd5;

    for (int iter = 0; iter < 1000; iter++) begin
      lfsr = {lfsr[62:0], lfsr[63] ^ lfsr[62] ^ lfsr[60] ^ lfsr[59]};

      // Periodically advance cur_bt by 0, 1, 2..6, or a large 16..35 idle gap.
      case (lfsr[3:0])
        4'd0, 4'd1, 4'd2, 4'd3, 4'd4, 4'd5: cur_bt = cur_bt;
        4'd6, 4'd7, 4'd8, 4'd9:             cur_bt = cur_bt + 32'd1;
        4'd10, 4'd11, 4'd12:                cur_bt = cur_bt + 32'(lfsr[6:4]) + 32'd1;
        4'd13, 4'd14:                       cur_bt = cur_bt + 32'd15 + 32'(lfsr[5:4]);
        default:                            cur_bt = cur_bt + 32'd25;
      endcase

      bbo = make_bbo(
        lfsr[7],
        10'd480 + 10'(lfsr[12:8]),
        lfsr[13],
        10'd500 + 10'(lfsr[18:14])
      );

      op_sel = (lfsr[20:19] == 2'b00) ? ITCH_OP_TRADE_P :
               (lfsr[20:19] == 2'b01) ? ITCH_OP_ADD     :
               (lfsr[20:19] == 2'b10) ? ITCH_OP_EXEC    : ITCH_OP_CANCEL;

      ev = make_itch(
        lfsr[21],
        op_sel,
        side_e'(lfsr[22]),
        10'd475 + 10'(lfsr[28:23]),
        lfsr[29],
        32'd10 + 32'(lfsr[39:30]),
        lfsr[40],
        make_ts(cur_bt, lfsr[56:41])
      );

      ex_bt = (lfsr[57] && (cur_bt >= 32'd2)) ? (cur_bt - 32'(lfsr[59:58])) : cur_bt;
      ex = make_exec(
        lfsr[60],
        side_e'(lfsr[61]),
        32'd5 + 32'(lfsr[49:42]),
        lfsr[62],
        make_ts(ex_bt, lfsr[31:16])
      );

      step_and_check(ev, ex, bbo, "random stress");

      if (iter == 500) begin
        apply_reset();
        cur_bt = 32'd0;
      end
    end
  endtask

  initial begin
    checks_run = 0;
    test_reset_and_zero_ts();
    test_exec_and_printable_gating();
    test_trade_p_classification();
    test_ring_wrap_and_aging();
    test_idle_gap_clearing();
    test_simultaneous_and_monotonic();
    test_random_stress();

    $display("[PASS] tb_volume_tracker: all %0d cycle-accurate scoreboard checks passed.", checks_run);
    $finish;
  end

endmodule
