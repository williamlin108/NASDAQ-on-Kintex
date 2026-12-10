`timescale 1ns / 1ps
/*
 * Deterministic ITCH timestamp-driven 16-micro-bucket signed aggressive volume
 * derivative and rolling order-flow tracker for the 0+ HFT engine.
 */

module volumeDerivativeTracker
  import hft_pkg::*;
#(
  parameter int unsigned BUCKET_SHIFT = 16 // bit-slice of ITCH timestamp_ns (~65.536 us/bucket; 16 buckets = ~1.05 ms)
) (
  input  logic        clk,
  input  logic        rst_n,
  input  itch_event_t itch_evt_i,
  input  exec_flow_t  exec_flow_i,
  input  bbo_queue_t  bbo_i,
  output vol_signal_t vol_sig_o
);

  /* Extract the 32-bit micro-bucket timestamp index starting at bit BUCKET_SHIFT. */
  function automatic logic [31:0] slice_bucket_time(input logic [47:0] ts_ns);
    return 32'(ts_ns >> BUCKET_SHIFT);
  endfunction

  /* Classify a printable ITCH 'P' trade as aggressive buy (1) or sell (0) against the BBO. */
  function automatic logic is_trade_p_buy(
    input logic                  price_in_range,
    input logic [PRICE_BITS-1:0] price_idx,
    input side_e                 evt_side,
    input logic                  bid_valid,
    input logic [PRICE_BITS-1:0] best_bid_idx,
    input logic                  ask_valid,
    input logic [PRICE_BITS-1:0] best_ask_idx
  );
    logic [PRICE_BITS:0] twice_px;
    logic [PRICE_BITS:0] bbo_sum;
    twice_px = {1'b0, price_idx} << 1;
    bbo_sum  = {1'b0, best_bid_idx} + {1'b0, best_ask_idx};

    if (ask_valid && price_in_range && (price_idx >= best_ask_idx)) begin
      return 1'b1;
    end else if (bid_valid && price_in_range && (price_idx <= best_bid_idx)) begin
      return 1'b0;
    end else if (bid_valid && ask_valid && price_in_range) begin
      return (twice_px >= bbo_sum);
    end else begin
      return (evt_side == SIDE_BID);
    end
  endfunction

  /* Compute the 16-bit expiration mask for micro-buckets elapsed since last_bt. */
  function automatic logic [15:0] compute_clear_mask(
    input logic        any_ts_valid,
    input logic        seen_ts,
    input logic [31:0] last_bt,
    input logic [31:0] active_bt
  );
    logic [15:0] mask;
    logic [31:0] delta;
    logic [3:0]  last_idx;
    logic [3:0]  offset;

    if (!any_ts_valid) begin
      return 16'h0000;
    end
    if (!seen_ts) begin
      return 16'hFFFF;
    end
    if (active_bt <= last_bt) begin
      return 16'h0000;
    end

    delta = active_bt - last_bt;
    if (delta >= 32'd16) begin
      return 16'hFFFF;
    end

    last_idx = last_bt[3:0];
    mask     = 16'h0000;
    for (int unsigned i = 0; i < 16; i++) begin
      offset  = 4'(i) - last_idx;
      mask[i] = (offset != 4'd0) && (offset <= delta[3:0]);
    end
    return mask;
  endfunction

  /* Update a single bucket after expiration clear and optional exec/trade accumulation. */
  function automatic logic [31:0] calc_next_bucket(
    input logic [31:0] prev_val,
    input logic        do_clear,
    input logic        add_exec,
    input logic [31:0] exec_shares,
    input logic        add_trade_p,
    input logic [31:0] trade_p_shares
  );
    logic [31:0] base_val;
    logic [31:0] inc_exec;
    logic [31:0] inc_p;
    base_val = do_clear    ? 32'd0       : prev_val;
    inc_exec = add_exec    ? exec_shares : 32'd0;
    inc_p    = add_trade_p ? trade_p_shares : 32'd0;
    return base_val + inc_exec + inc_p;
  endfunction

  /* Sum four contiguous modulo-16 ring-buffer buckets backwards from start_idx. */
  function automatic logic [31:0] sum4_window(
    input logic [15:0][31:0] buckets,
    input logic [3:0]        start_idx
  );
    logic [3:0] i0, i1, i2, i3;
    i0 = start_idx;
    i1 = start_idx - 4'd1;
    i2 = start_idx - 4'd2;
    i3 = start_idx - 4'd3;
    return (buckets[i0] + buckets[i1]) + (buckets[i2] + buckets[i3]);
  endfunction

  /* Sum all 16 micro-buckets using a balanced 4-level binary adder tree. */
  function automatic logic [31:0] sum16_buckets(input logic [15:0][31:0] buckets);
    logic [31:0] s0, s1, s2, s3, s4, s5, s6, s7;
    logic [31:0] q0, q1, q2, q3;
    s0 = buckets[0]  + buckets[1];
    s1 = buckets[2]  + buckets[3];
    s2 = buckets[4]  + buckets[5];
    s3 = buckets[6]  + buckets[7];
    s4 = buckets[8]  + buckets[9];
    s5 = buckets[10] + buckets[11];
    s6 = buckets[12] + buckets[13];
    s7 = buckets[14] + buckets[15];
    q0 = s0 + s1;
    q1 = s2 + s3;
    q2 = s4 + s5;
    q3 = s6 + s7;
    return (q0 + q1) + (q2 + q3);
  endfunction

  logic              has_seen_ts;
  logic [31:0]       last_bucket_time;
  logic [15:0][31:0] buy_bucket;
  logic [15:0][31:0] sell_bucket;

  logic              any_ts_valid;
  logic [31:0]       exec_bt;
  logic [31:0]       itch_bt;
  logic [31:0]       cand_bt;
  logic [31:0]       active_bt;
  logic [15:0]       clear_mask;

  logic              exec_buy_en;
  logic              exec_sell_en;
  logic [3:0]        exec_idx;

  logic              trade_p_buy_en;
  logic              trade_p_sell_en;
  logic [3:0]        trade_p_idx;

  logic [15:0][31:0] next_buy_bucket;
  logic [15:0][31:0] next_sell_bucket;

  /* Advance bucket time monotonically so slightly delayed exec_flow_i never rewinds it. */
  always_comb begin
    logic exec_active;
    logic trade_p_active;
    logic trade_p_is_buy;

    any_ts_valid = exec_flow_i.valid || itch_evt_i.valid;
    exec_bt      = slice_bucket_time(exec_flow_i.timestamp_ns);
    itch_bt      = slice_bucket_time(itch_evt_i.timestamp_ns);

    if (exec_flow_i.valid && itch_evt_i.valid) begin
      cand_bt = (itch_bt >= exec_bt) ? itch_bt : exec_bt;
    end else if (exec_flow_i.valid) begin
      cand_bt = exec_bt;
    end else begin
      cand_bt = itch_bt;
    end

    if (!any_ts_valid) begin
      active_bt = last_bucket_time;
    end else if (!has_seen_ts || (cand_bt > last_bucket_time)) begin
      active_bt = cand_bt;
    end else begin
      active_bt = last_bucket_time;
    end

    clear_mask = compute_clear_mask(any_ts_valid, has_seen_ts, last_bucket_time, active_bt);

    exec_active  = exec_flow_i.valid && exec_flow_i.printable && ((active_bt - exec_bt) < 32'd16);
    exec_buy_en  = exec_active && (exec_flow_i.resting_side == SIDE_ASK);
    exec_sell_en = exec_active && (exec_flow_i.resting_side == SIDE_BID);
    exec_idx     = exec_bt[3:0];

    trade_p_active = itch_evt_i.valid && (itch_evt_i.op == ITCH_OP_TRADE_P) &&
                     itch_evt_i.printable && ((active_bt - itch_bt) < 32'd16);
    trade_p_is_buy = is_trade_p_buy(
      itch_evt_i.price_in_range,
      itch_evt_i.price_idx,
      itch_evt_i.side,
      bbo_i.bid_valid,
      bbo_i.best_bid_idx,
      bbo_i.ask_valid,
      bbo_i.best_ask_idx
    );
    trade_p_buy_en  = trade_p_active && trade_p_is_buy;
    trade_p_sell_en = trade_p_active && !trade_p_is_buy;
    trade_p_idx     = itch_bt[3:0];

    for (int unsigned i = 0; i < 16; i++) begin
      next_buy_bucket[i] = calc_next_bucket(
        buy_bucket[i],
        clear_mask[i],
        exec_buy_en && (exec_idx == 4'(i)),
        exec_flow_i.shares,
        trade_p_buy_en && (trade_p_idx == 4'(i)),
        itch_evt_i.shares
      );
      next_sell_bucket[i] = calc_next_bucket(
        sell_bucket[i],
        clear_mask[i],
        exec_sell_en && (exec_idx == 4'(i)),
        exec_flow_i.shares,
        trade_p_sell_en && (trade_p_idx == 4'(i)),
        itch_evt_i.shares
      );
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      has_seen_ts      <= 1'b0;
      last_bucket_time <= 32'd0;
      buy_bucket       <= '0;
      sell_bucket      <= '0;
    end else begin
      if (any_ts_valid) begin
        has_seen_ts      <= 1'b1;
        last_bucket_time <= active_bt;
      end
      buy_bucket  <= next_buy_bucket;
      sell_bucket <= next_sell_bucket;
    end
  end

  /* Compute 4-bucket Recent vs Prior derivatives and 16-bucket rolling sums. */
  logic [3:0]  curr_idx;
  logic [3:0]  prior_idx;
  logic [31:0] recent_buy;
  logic [31:0] prior_buy;
  logic [31:0] recent_sell;
  logic [31:0] prior_sell;

  always_comb begin
    curr_idx    = last_bucket_time[3:0];
    prior_idx   = curr_idx - 4'd4;
    recent_buy  = sum4_window(buy_bucket,  curr_idx);
    prior_buy   = sum4_window(buy_bucket,  prior_idx);
    recent_sell = sum4_window(sell_bucket, curr_idx);
    prior_sell  = sum4_window(sell_bucket, prior_idx);

    vol_sig_o.dv_buy           = signed'(recent_buy)  - signed'(prior_buy);
    vol_sig_o.dv_sell          = signed'(recent_sell) - signed'(prior_sell);
    vol_sig_o.net_flow         = signed'(recent_buy)  - signed'(recent_sell);
    vol_sig_o.rolling_buy_vol  = sum16_buckets(buy_bucket);
    vol_sig_o.rolling_sell_vol = sum16_buckets(sell_bucket);
  end

  /* Tie off struct fields not needed by volume tracking to satisfy strict lint. */
  wire _unused_ok = &{
    1'b0,
    itch_evt_i.order_ref,
    itch_evt_i.price,
    bbo_i.best_bid_shares,
    bbo_i.best_ask_shares,
    bbo_i.my_order_active,
    bbo_i.my_order_side,
    bbo_i.my_order_idx,
    bbo_i.my_shares_before,
    bbo_i.my_shares_after,
    bbo_i.queried_bid_shares,
    bbo_i.queried_ask_shares
  };

endmodule
