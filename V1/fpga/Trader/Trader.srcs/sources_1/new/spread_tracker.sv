`timescale 1ns / 1ps
/*
 * Unified 1-op/cycle order-book depth, 1-cycle hierarchical BBO encoder,
 * execution-flow resolver, and generation-tagged queue-position tracker.
 *
 * Architecture:
 *   - Stage 0 (combinational): hashes incoming itch_evt_i.order_ref into the
 *     4-way UltraRAM memoryHandler.
 *   - Stage 1 (1 cycle later): resolves order lookup with full write-to-read
 *     bypass, updates per-tick Bid/Ask share depths + 1024-bit non-empty
 *     bitmaps, emits exec_flow_o on ITCH_OP_EXEC hits, and maintains our live
 *     or replay queue position (my_shares_before / my_shares_after).
 */

module spread_tracker
  import hft_pkg::*;
#(
  parameter int unsigned HASH_IDX_W = 12 // 4K/way (16K orders) default; parameterized up to 14 (64K orders) for XCKU3P URAM
) (
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic                  cfg_replay_mode_i,
  input  itch_event_t           itch_evt_i,
  input  logic                  order_sent_valid_i,
  input  side_e                 order_sent_side_i,
  input  logic [PRICE_BITS-1:0] order_sent_price_idx_i,
  input  logic [31:0]           order_sent_shares_i,
  input  ouch_rx_evt_t          ouch_rx_i,
  input  logic                  order_clear_i,
  input  logic [PRICE_BITS-1:0] query_price_idx_i,
  output bbo_queue_t            bbo_o,
  output exec_flow_t            exec_flow_o
);

  localparam int unsigned INFLIGHT_DEPTH = 16;

  typedef struct packed {
    logic [63:0] order_ref;
    logic [31:0] shares;
    logic [31:0] depth_before;
  } inflight_entry_t;

  /* Return 1 when an ITCH operation accesses or mutates the order book. */
  function automatic logic is_book_op(input itch_op_e op);
    case (op)
      ITCH_OP_ADD,
      ITCH_OP_EXEC,
      ITCH_OP_CANCEL,
      ITCH_OP_DELETE,
      ITCH_OP_REPLACE_DEL,
      ITCH_OP_REPLACE_ADD: return 1'b1;
      default:             return 1'b0;
    endcase
  endfunction

  /* Add two 32-bit share counts with unsigned saturation at 32'hFFFF_FFFF. */
  function automatic logic [31:0] sat_add32(input logic [31:0] a, input logic [31:0] b);
    logic [32:0] sum;
    sum = {1'b0, a} + {1'b0, b};
    return sum[32] ? 32'hFFFF_FFFF : sum[31:0];
  endfunction

  /* Subtract b from a with unsigned saturation at zero. */
  function automatic logic [31:0] sat_sub32(input logic [31:0] a, input logic [31:0] b);
    return (a > b) ? (a - b) : 32'd0;
  endfunction

  /* Return the highest set bit index (31 down to 0) of a 32-bit word. */
  function automatic logic [4:0] msb_idx32(input logic [31:0] word);
    logic [4:0] idx;
    idx = 5'd0;
    for (int b = 0; b < 32; b++) begin
      if (word[b]) begin
        idx = 5'(b);
      end
    end
    return idx;
  endfunction

  /* Return the lowest set bit index (0 up to 31) of a 32-bit word. */
  function automatic logic [4:0] lsb_idx32(input logic [31:0] word);
    logic [4:0] idx;
    idx = 5'd0;
    for (int b = 31; b >= 0; b--) begin
      if (word[b]) begin
        idx = 5'(b);
      end
    end
    return idx;
  endfunction

  /* Encode highest active bit across 1024 levels via a 32x32 hierarchy; returns {valid, idx}. */
  function automatic logic [PRICE_BITS:0] encode_best_bid(
    input logic [NUM_PRICE_LEVELS-1:0] bitmap
  );
    logic [31:0] grp_nonempty;
    logic [4:0]  best_grp;
    logic [31:0] sel_word;
    logic [4:0]  best_off;
    for (int g = 0; g < 32; g++) begin
      grp_nonempty[g] = |bitmap[32*g +: 32];
    end
    if (grp_nonempty == 32'd0) begin
      return '0;
    end
    best_grp = msb_idx32(grp_nonempty);
    sel_word = bitmap[{best_grp, 5'd0} +: 32];
    best_off = msb_idx32(sel_word);
    return {1'b1, best_grp, best_off};
  endfunction

  /* Encode lowest active bit across 1024 levels via a 32x32 hierarchy; returns {valid, idx}. */
  function automatic logic [PRICE_BITS:0] encode_best_ask(
    input logic [NUM_PRICE_LEVELS-1:0] bitmap
  );
    logic [31:0] grp_nonempty;
    logic [4:0]  best_grp;
    logic [31:0] sel_word;
    logic [4:0]  best_off;
    for (int g = 0; g < 32; g++) begin
      grp_nonempty[g] = |bitmap[32*g +: 32];
    end
    if (grp_nonempty == 32'd0) begin
      return '0;
    end
    best_grp = lsb_idx32(grp_nonempty);
    sel_word = bitmap[{best_grp, 5'd0} +: 32];
    best_off = lsb_idx32(sel_word);
    return {1'b1, best_grp, best_off};
  endfunction

  /*
   * Price-level share tables in Distributed RAM (LUTRAM) gated by flip-flop
   * non-empty bitmaps. Gating with bid_nonempty_q / ask_nonempty_q resets all
   * 2,048 levels to exact zero in 1 cycle while providing O(1) multi-port reads.
   */
  (* ram_style = "distributed" *) logic [31:0] bid_shares_mem [0:NUM_PRICE_LEVELS-1];
  (* ram_style = "distributed" *) logic [31:0] ask_shares_mem [0:NUM_PRICE_LEVELS-1];
  logic [NUM_PRICE_LEVELS-1:0] bid_nonempty_q;
  logic [NUM_PRICE_LEVELS-1:0] ask_nonempty_q;

  /* Stage 0 -> Stage 1 ITCH pipeline registers. */
  logic                  s0_mh_req_valid;
  logic                  s1_valid_q;
  itch_op_e              s1_op_q;
  logic [63:0]           s1_order_ref_q;
  side_e                 s1_side_q;
  logic [PRICE_BITS-1:0] s1_price_idx_q;
  logic                  s1_price_in_range_q;
  logic [31:0]           s1_shares_q;
  logic                  s1_printable_q;
  logic [47:0]           s1_timestamp_ns_q;

  /* Replace micro-op state latched from ITCH_OP_REPLACE_DEL to ITCH_OP_REPLACE_ADD. */
  logic                  replace_orig_valid_q;
  side_e                 inherited_side_q;

  /* memoryHandler Stage 1 interface wires. */
  logic                  mh_s1_hit;
  side_e                 mh_s1_side;
  logic [PRICE_BITS-1:0] mh_s1_price_idx;
  logic [31:0]           mh_s1_shares;
  logic [GEN_BITS-1:0]   mh_s1_gen;
  logic                  mh_s1_can_insert;

  logic                  mh_s1_wr_en;
  logic                  mh_s1_wr_delete;
  side_e                 mh_s1_wr_side;
  logic [PRICE_BITS-1:0] mh_s1_wr_price_idx;
  logic [31:0]           mh_s1_wr_shares;
  logic [GEN_BITS-1:0]   mh_s1_wr_gen;

  /* Queue-position and 16-entry inflight CAM registers. */
  logic [GEN_BITS-1:0]   current_gen_q;
  logic                  inflight_q;
  logic [4:0]            inflight_cnt_q;
  inflight_entry_t       inflight_cam_q        [INFLIGHT_DEPTH];
  logic [15:0]           inflight_after_mask_q;

  logic                  my_order_active_q;
  side_e                 my_order_side_q;
  logic [PRICE_BITS-1:0] my_order_idx_q;
  logic [31:0]           pending_shares_q;
  logic [GEN_BITS-1:0]   my_order_gen_q;
  logic [31:0]           my_shares_before_q;
  logic [31:0]           my_shares_after_q;
  logic                  my_order_ref_valid_q;
  logic [63:0]           my_order_ref_q;

  assign s0_mh_req_valid = itch_evt_i.valid && is_book_op(itch_evt_i.op);

  memoryHandler #(
    .HASH_IDX_W (HASH_IDX_W),
    .VCAM_DEPTH (INFLIGHT_DEPTH)
  ) u_memory_handler (
    .clk               (clk),
    .rst_n             (rst_n),
    .s0_req_valid_i    (s0_mh_req_valid),
    .s0_order_ref_i    (itch_evt_i.order_ref),
    .s1_hit_o          (mh_s1_hit),
    .s1_side_o         (mh_s1_side),
    .s1_price_idx_o    (mh_s1_price_idx),
    .s1_shares_o       (mh_s1_shares),
    .s1_gen_o          (mh_s1_gen),
    .s1_can_insert_o   (mh_s1_can_insert),
    .s1_wr_en_i        (mh_s1_wr_en),
    .s1_wr_delete_i    (mh_s1_wr_delete),
    .s1_wr_side_i      (mh_s1_wr_side),
    .s1_wr_price_idx_i (mh_s1_wr_price_idx),
    .s1_wr_shares_i    (mh_s1_wr_shares),
    .s1_wr_gen_i       (mh_s1_wr_gen)
  );

  /* Stage 0 -> Stage 1 pipeline latch. */
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s1_valid_q          <= 1'b0;
      s1_op_q             <= ITCH_OP_NONE;
      s1_order_ref_q      <= 64'd0;
      s1_side_q           <= SIDE_BID;
      s1_price_idx_q      <= '0;
      s1_price_in_range_q <= 1'b0;
      s1_shares_q         <= 32'd0;
      s1_printable_q      <= 1'b0;
      s1_timestamp_ns_q   <= 48'd0;
    end else begin
      s1_valid_q          <= s0_mh_req_valid;
      s1_op_q             <= itch_evt_i.op;
      s1_order_ref_q      <= itch_evt_i.order_ref;
      s1_side_q           <= itch_evt_i.side;
      s1_price_idx_q      <= itch_evt_i.price_idx;
      s1_price_in_range_q <= itch_evt_i.price_in_range;
      s1_shares_q         <= itch_evt_i.shares;
      s1_printable_q      <= itch_evt_i.printable;
      s1_timestamp_ns_q   <= itch_evt_i.timestamp_ns;
    end
  end

  /* Stage 1 book mutation decode. */
  logic                  s1_do_add;
  logic                  s1_do_sub;
  side_e                 s1_act_side;
  logic [PRICE_BITS-1:0] s1_act_price_idx;
  logic [31:0]           s1_act_shares;
  logic                  s1_exec_valid;
  logic [31:0]           s1_old_depth;
  logic [31:0]           s1_new_depth;

  always_comb begin
    s1_do_add          = 1'b0;
    s1_do_sub          = 1'b0;
    s1_act_side        = SIDE_BID;
    s1_act_price_idx   = '0;
    s1_act_shares      = 32'd0;
    s1_exec_valid      = 1'b0;

    mh_s1_wr_en        = 1'b0;
    mh_s1_wr_delete    = 1'b0;
    mh_s1_wr_side      = SIDE_BID;
    mh_s1_wr_price_idx = '0;
    mh_s1_wr_shares    = 32'd0;

    if (s1_valid_q) begin
      case (s1_op_q)
        ITCH_OP_ADD: begin
          if (s1_price_in_range_q && (s1_shares_q != 32'd0) && !mh_s1_hit && mh_s1_can_insert) begin
            s1_do_add          = 1'b1;
            s1_act_side        = s1_side_q;
            s1_act_price_idx   = s1_price_idx_q;
            s1_act_shares      = s1_shares_q;
            mh_s1_wr_en        = 1'b1;
            mh_s1_wr_side      = s1_side_q;
            mh_s1_wr_price_idx = s1_price_idx_q;
            mh_s1_wr_shares    = s1_shares_q;
          end
        end

        ITCH_OP_REPLACE_ADD: begin
          if (replace_orig_valid_q && s1_price_in_range_q && (s1_shares_q != 32'd0) &&
              !mh_s1_hit && mh_s1_can_insert) begin
            s1_do_add          = 1'b1;
            s1_act_side        = inherited_side_q;
            s1_act_price_idx   = s1_price_idx_q;
            s1_act_shares      = s1_shares_q;
            mh_s1_wr_en        = 1'b1;
            mh_s1_wr_side      = inherited_side_q;
            mh_s1_wr_price_idx = s1_price_idx_q;
            mh_s1_wr_shares    = s1_shares_q;
          end
        end

        ITCH_OP_EXEC: begin
          if (mh_s1_hit) begin
            s1_act_shares      = (s1_shares_q >= mh_s1_shares) ? mh_s1_shares : s1_shares_q;
            s1_do_sub          = 1'b1;
            s1_act_side        = mh_s1_side;
            s1_act_price_idx   = mh_s1_price_idx;
            s1_exec_valid      = 1'b1;
            mh_s1_wr_en        = 1'b1;
            mh_s1_wr_delete    = (mh_s1_shares == s1_act_shares);
            mh_s1_wr_side      = mh_s1_side;
            mh_s1_wr_price_idx = mh_s1_price_idx;
            mh_s1_wr_shares    = mh_s1_shares - s1_act_shares;
          end
        end

        ITCH_OP_CANCEL: begin
          if (mh_s1_hit) begin
            s1_act_shares      = (s1_shares_q >= mh_s1_shares) ? mh_s1_shares : s1_shares_q;
            s1_do_sub          = 1'b1;
            s1_act_side        = mh_s1_side;
            s1_act_price_idx   = mh_s1_price_idx;
            mh_s1_wr_en        = 1'b1;
            mh_s1_wr_delete    = (mh_s1_shares == s1_act_shares);
            mh_s1_wr_side      = mh_s1_side;
            mh_s1_wr_price_idx = mh_s1_price_idx;
            mh_s1_wr_shares    = mh_s1_shares - s1_act_shares;
          end
        end

        ITCH_OP_DELETE,
        ITCH_OP_REPLACE_DEL: begin
          if (mh_s1_hit) begin
            s1_do_sub          = 1'b1;
            s1_act_side        = mh_s1_side;
            s1_act_price_idx   = mh_s1_price_idx;
            s1_act_shares      = mh_s1_shares;
            mh_s1_wr_en        = 1'b1;
            mh_s1_wr_delete    = 1'b1;
          end
        end

        default: begin
        end
      endcase
    end

    if (s1_act_side == SIDE_BID) begin
      s1_old_depth = bid_nonempty_q[s1_act_price_idx] ? bid_shares_mem[s1_act_price_idx] : 32'd0;
    end else begin
      s1_old_depth = ask_nonempty_q[s1_act_price_idx] ? ask_shares_mem[s1_act_price_idx] : 32'd0;
    end

    if (s1_do_add) begin
      s1_new_depth = sat_add32(s1_old_depth, s1_act_shares);
    end else if (s1_do_sub) begin
      s1_new_depth = sat_sub32(s1_old_depth, s1_act_shares);
    end else begin
      s1_new_depth = s1_old_depth;
    end
  end

  /* Inherited-side latch for two-cycle ITCH 'U' replace pairs. */
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      replace_orig_valid_q <= 1'b0;
      inherited_side_q     <= SIDE_BID;
    end else if (s1_valid_q) begin
      if (s1_op_q == ITCH_OP_REPLACE_DEL) begin
        replace_orig_valid_q <= mh_s1_hit;
        if (mh_s1_hit) begin
          inherited_side_q <= mh_s1_side;
        end
      end else if (s1_op_q == ITCH_OP_REPLACE_ADD) begin
        replace_orig_valid_q <= 1'b0;
      end
    end
  end

  /* Synchronous Distributed-RAM share updates and non-empty bitmaps. */
  always_ff @(posedge clk) begin
    if ((s1_do_add || s1_do_sub) && (s1_act_side == SIDE_BID)) begin
      bid_shares_mem[s1_act_price_idx] <= s1_new_depth;
    end
    if ((s1_do_add || s1_do_sub) && (s1_act_side == SIDE_ASK)) begin
      ask_shares_mem[s1_act_price_idx] <= s1_new_depth;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      bid_nonempty_q <= '0;
      ask_nonempty_q <= '0;
    end else if (s1_do_add || s1_do_sub) begin
      if (s1_act_side == SIDE_BID) begin
        bid_nonempty_q[s1_act_price_idx] <= (s1_new_depth != 32'd0);
      end else begin
        ask_nonempty_q[s1_act_price_idx] <= (s1_new_depth != 32'd0);
      end
    end
  end

  /* Execution-flow pulse output aligned with Stage 1 commit. */
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      exec_flow_o <= '0;
    end else if (s1_exec_valid) begin
      exec_flow_o.valid        <= 1'b1;
      exec_flow_o.resting_side <= mh_s1_side;
      exec_flow_o.shares       <= s1_act_shares;
      exec_flow_o.printable    <= s1_printable_q;
      exec_flow_o.timestamp_ns <= s1_timestamp_ns_q;
    end else begin
      exec_flow_o.valid        <= 1'b0;
      exec_flow_o.resting_side <= SIDE_BID;
      exec_flow_o.shares       <= 32'd0;
      exec_flow_o.printable    <= 1'b0;
      exec_flow_o.timestamp_ns <= 48'd0;
    end
  end

  /* Inflight CAM lookup and active-order queue-position combinational helpers. */
  logic                  ouch_accept;
  logic                  ouch_term;
  side_e                 accept_side;
  logic [PRICE_BITS-1:0] accept_idx;
  logic [GEN_BITS-1:0]   next_gen;

  logic                  cam_match_found;
  logic [3:0]            cam_match_idx;
  logic [31:0]           cam_after_sum;
  logic [15:0]           cam_after_mask_init;

  logic                  s1_at_accept_lvl;
  logic [31:0]           accept_lvl_pre_depth;
  logic [31:0]           accept_lvl_post_depth;

  logic                  after_cam_sub_hit;
  logic [3:0]            after_cam_sub_idx;

  logic                  inflight_sub_cam_hit;
  logic [3:0]            inflight_sub_cam_idx;

  logic [31:0]           accept_init_before;
  logic [31:0]           accept_init_after;
  logic [15:0]           accept_next_mask;
  logic                  active_is_self_live;

  always_comb begin
    ouch_accept = ouch_rx_i.valid && (ouch_rx_i.evt == OUCH_EVT_ACCEPTED);
    ouch_term   = ouch_rx_i.valid &&
                  ((ouch_rx_i.evt == OUCH_EVT_CANCELED) || (ouch_rx_i.evt == OUCH_EVT_REJECTED));
    accept_side = order_sent_valid_i ? order_sent_side_i      : my_order_side_q;
    accept_idx  = order_sent_valid_i ? order_sent_price_idx_i : my_order_idx_q;
    next_gen    = current_gen_q + 8'd1;

    cam_match_found = 1'b0;
    cam_match_idx   = 4'd0;
    for (int i = INFLIGHT_DEPTH - 1; i >= 0; i--) begin
      if (!cfg_replay_mode_i && inflight_q && !order_sent_valid_i &&
          (5'(i) < inflight_cnt_q) && (inflight_cam_q[i].order_ref == ouch_rx_i.order_ref)) begin
        cam_match_found = 1'b1;
        cam_match_idx   = 4'(i);
      end
    end

    cam_after_sum       = 32'd0;
    cam_after_mask_init = 16'd0;
    for (int j = 0; j < INFLIGHT_DEPTH; j++) begin
      if (cam_match_found && (5'(j) > {1'b0, cam_match_idx}) && (5'(j) < inflight_cnt_q) &&
          (inflight_cam_q[j].order_ref != ouch_rx_i.order_ref)) begin
        cam_after_sum          = sat_add32(cam_after_sum, inflight_cam_q[j].shares);
        cam_after_mask_init[j] = (inflight_cam_q[j].shares != 32'd0);
      end
    end

    if (accept_side == SIDE_BID) begin
      accept_lvl_pre_depth = bid_nonempty_q[accept_idx] ? bid_shares_mem[accept_idx] : 32'd0;
    end else begin
      accept_lvl_pre_depth = ask_nonempty_q[accept_idx] ? ask_shares_mem[accept_idx] : 32'd0;
    end

    s1_at_accept_lvl = (s1_do_add || s1_do_sub) &&
                       (s1_act_side == accept_side) && (s1_act_price_idx == accept_idx);
    accept_lvl_post_depth = s1_at_accept_lvl ? s1_new_depth : accept_lvl_pre_depth;

    after_cam_sub_hit = 1'b0;
    after_cam_sub_idx = 4'd0;
    for (int j = 0; j < INFLIGHT_DEPTH; j++) begin
      if (inflight_after_mask_q[j] && (inflight_cam_q[j].order_ref == s1_order_ref_q)) begin
        after_cam_sub_hit = 1'b1;
        after_cam_sub_idx = 4'(j);
      end
    end

    inflight_sub_cam_hit = 1'b0;
    inflight_sub_cam_idx = 4'd0;
    for (int j = 0; j < INFLIGHT_DEPTH; j++) begin
      if (inflight_q && (5'(j) < inflight_cnt_q) &&
          (inflight_cam_q[j].order_ref == s1_order_ref_q)) begin
        inflight_sub_cam_hit = 1'b1;
        inflight_sub_cam_idx = 4'(j);
      end
    end

    accept_init_before = accept_lvl_post_depth;
    accept_init_after  = 32'd0;
    accept_next_mask   = 16'd0;
    if (cam_match_found) begin
      accept_init_before = inflight_cam_q[cam_match_idx].depth_before;
      accept_init_after  = cam_after_sum;
      accept_next_mask   = cam_after_mask_init;
      if (s1_at_accept_lvl && (s1_order_ref_q != ouch_rx_i.order_ref)) begin
        if (s1_do_add) begin
          accept_init_after = sat_add32(accept_init_after, s1_act_shares);
        end else if (s1_do_sub) begin
          if (inflight_sub_cam_hit && (inflight_sub_cam_idx > cam_match_idx)) begin
            accept_init_after = sat_sub32(cam_after_sum, s1_act_shares);
            if (mh_s1_wr_delete) begin
              accept_next_mask[inflight_sub_cam_idx] = 1'b0;
            end
          end else if (!inflight_sub_cam_hit || (inflight_sub_cam_idx < cam_match_idx)) begin
            accept_init_before = sat_sub32(accept_init_before, s1_act_shares);
          end
        end
      end
    end else if (!cfg_replay_mode_i && s1_at_accept_lvl && s1_do_add &&
                 (s1_order_ref_q == ouch_rx_i.order_ref)) begin
      accept_init_before = accept_lvl_pre_depth;
    end

    active_is_self_live = (!cfg_replay_mode_i) && my_order_ref_valid_q &&
                          (s1_order_ref_q == my_order_ref_q);

    /*
     * Tag concurrent S1 insertions with next_gen only when OUCH_EVT_ACCEPTED
     * already matched an earlier inflight entry k, placing this S1 arrival behind us.
     */
    if (ouch_accept && cam_match_found) begin
      mh_s1_wr_gen = next_gen;
    end else begin
      mh_s1_wr_gen = current_gen_q;
    end
  end

  /* Sequential queue-position, generation counter, and inflight CAM updates. */
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      current_gen_q         <= 8'd0;
      inflight_q            <= 1'b0;
      inflight_cnt_q        <= 5'd0;
      inflight_after_mask_q <= 16'd0;
      my_order_active_q     <= 1'b0;
      my_order_side_q       <= SIDE_BID;
      my_order_idx_q        <= '0;
      pending_shares_q      <= 32'd0;
      my_order_gen_q        <= 8'd0;
      my_shares_before_q    <= 32'd0;
      my_shares_after_q     <= 32'd0;
      my_order_ref_valid_q  <= 1'b0;
      my_order_ref_q        <= 64'd0;
      for (int i = 0; i < INFLIGHT_DEPTH; i++) begin
        inflight_cam_q[i] <= '0;
      end
    end else if (order_sent_valid_i && !ouch_accept) begin
      inflight_q            <= 1'b1;
      inflight_cnt_q        <= 5'd0;
      inflight_after_mask_q <= 16'd0;
      my_order_active_q     <= 1'b0;
      my_order_side_q       <= order_sent_side_i;
      my_order_idx_q        <= order_sent_price_idx_i;
      pending_shares_q      <= order_sent_shares_i;
      my_shares_before_q    <= 32'd0;
      my_shares_after_q     <= 32'd0;
      my_order_ref_valid_q  <= 1'b0;
      my_order_ref_q        <= 64'd0;
    end else if (!order_sent_valid_i && (order_clear_i || ouch_term)) begin
      inflight_q            <= 1'b0;
      inflight_cnt_q        <= 5'd0;
      inflight_after_mask_q <= 16'd0;
      my_order_active_q     <= 1'b0;
      my_shares_before_q    <= 32'd0;
      my_shares_after_q     <= 32'd0;
      my_order_ref_valid_q  <= 1'b0;
    end else if (ouch_accept) begin
      current_gen_q         <= next_gen;
      my_order_gen_q        <= next_gen;
      my_order_active_q     <= 1'b1;
      inflight_q            <= 1'b0;
      my_order_side_q       <= accept_side;
      my_order_idx_q        <= accept_idx;
      my_order_ref_valid_q  <= 1'b1;
      my_order_ref_q        <= ouch_rx_i.order_ref;
      my_shares_before_q    <= accept_init_before;
      my_shares_after_q     <= accept_init_after;
      inflight_after_mask_q <= accept_next_mask;
      if (order_sent_valid_i) begin
        pending_shares_q <= order_sent_shares_i;
        inflight_cnt_q   <= 5'd0;
      end
    end else begin
      if (inflight_q && (s1_act_side == my_order_side_q) && (s1_act_price_idx == my_order_idx_q)) begin
        if (s1_do_add && (inflight_cnt_q < 5'd16)) begin
          inflight_cam_q[inflight_cnt_q[3:0]] <= '{
            order_ref:    s1_order_ref_q,
            shares:       s1_act_shares,
            depth_before: s1_old_depth
          };
          inflight_cnt_q <= inflight_cnt_q + 5'd1;
        end else if (s1_do_sub) begin
          for (int j = 0; j < INFLIGHT_DEPTH; j++) begin
            if (5'(j) < inflight_cnt_q) begin
              if (inflight_sub_cam_hit && (4'(j) == inflight_sub_cam_idx)) begin
                inflight_cam_q[j].shares <= sat_sub32(inflight_cam_q[j].shares, s1_act_shares);
              end else if (!inflight_sub_cam_hit || (4'(j) > inflight_sub_cam_idx)) begin
                inflight_cam_q[j].depth_before <= sat_sub32(inflight_cam_q[j].depth_before, s1_act_shares);
              end
            end
          end
        end
      end

      if (my_order_active_q && (s1_act_side == my_order_side_q) &&
          (s1_act_price_idx == my_order_idx_q) && !active_is_self_live) begin
        if (s1_do_add) begin
          my_shares_after_q <= sat_add32(my_shares_after_q, s1_act_shares);
        end else if (s1_do_sub) begin
          if ((mh_s1_gen == my_order_gen_q) || after_cam_sub_hit) begin
            my_shares_after_q <= sat_sub32(my_shares_after_q, s1_act_shares);
            if (after_cam_sub_hit && mh_s1_wr_delete) begin
              inflight_after_mask_q[after_cam_sub_idx] <= 1'b0;
            end
          end else begin
            my_shares_before_q <= sat_sub32(my_shares_before_q, s1_act_shares);
          end
        end
      end
    end
  end

  /* Combinational O(1) BBO priority encoding and queried-depth outputs. */
  logic [PRICE_BITS:0] bid_enc;
  logic [PRICE_BITS:0] ask_enc;

  always_comb begin
    bid_enc = encode_best_bid(bid_nonempty_q);
    ask_enc = encode_best_ask(ask_nonempty_q);

    bbo_o.bid_valid       = bid_enc[PRICE_BITS];
    bbo_o.best_bid_idx    = bid_enc[PRICE_BITS-1:0];
    bbo_o.best_bid_shares = bid_enc[PRICE_BITS]
                          ? bid_shares_mem[bid_enc[PRICE_BITS-1:0]]
                          : 32'd0;

    bbo_o.ask_valid       = ask_enc[PRICE_BITS];
    bbo_o.best_ask_idx    = ask_enc[PRICE_BITS-1:0];
    bbo_o.best_ask_shares = ask_enc[PRICE_BITS]
                          ? ask_shares_mem[ask_enc[PRICE_BITS-1:0]]
                          : 32'd0;

    bbo_o.my_order_active  = my_order_active_q;
    bbo_o.my_order_side    = my_order_side_q;
    bbo_o.my_order_idx     = my_order_idx_q;
    bbo_o.my_shares_before = my_shares_before_q;
    bbo_o.my_shares_after  = my_shares_after_q;

    bbo_o.queried_bid_shares = bid_nonempty_q[query_price_idx_i]
                             ? bid_shares_mem[query_price_idx_i]
                             : 32'd0;
    bbo_o.queried_ask_shares = ask_nonempty_q[query_price_idx_i]
                             ? ask_shares_mem[query_price_idx_i]
                             : 32'd0;
  end

  /* Tie off unused struct fields carried on shared bus types. */
  wire _unused_ok = &{
    1'b0,
    itch_evt_i.price,
    ouch_rx_i.token,
    ouch_rx_i.exec_shares,
    ouch_rx_i.exec_price,
    pending_shares_q
  };

endmodule
