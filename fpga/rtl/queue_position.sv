`timescale 1ns / 1ps
/*
 * queue_position: tracks where our one resting order sits in the queue at its price.
 *
 * Spec: handoff sections "Generation counter and the ack race", "Spread tracker data
 * structures" (mini array notes), "Sanity checks" and "Fault handling"; ports and timing
 * in docs/interfaces.md.
 *
 * Life of one order:
 *   IDLE      -> IN_FLIGHT  on send_valid: remember our side/idx, clear the mini array.
 *   IN_FLIGHT                every add at our side/idx is appended to the mini array with
 *                            the level shares just before it (q_shares in its cycle); minus
 *                            deltas keep each entry's shares and "before" current (shadow
 *                            counters). OUCH_ACCEPTED gives our exchange ref; the claim
 *                            happens when that ref and its add have both been seen.
 *   CLAIM_DRAIN              hold is raised; deltas still in the hashmap pipeline keep being
 *                            captured until pipe_empty says the stream is quiet.
 *   CLAIM_WALK               gen_cur += 1, then every entry behind ours gets setgen(gen_cur)
 *                            one per cycle (valid/ready) while shares_after sums them.
 *   LIVE                     counters follow the deltas at our side/idx using the gen rule;
 *                            the delta for our ref with gone = 1 ends the order -> IDLE.
 *
 * Delta pipeline inside this module: stage A is the cycle d_valid is high (append, and the
 * wide ref compares whose results are registered); stage B is the next cycle, which uses
 * the registered compares to update the shadow counters, the live counters and to claim.
 *
 * Coordinator's design with these local choices (marked "choice" in the code too):
 *   - CLAIMING is split into CLAIM_DRAIN and CLAIM_WALK.
 *   - send_valid restarts tracking from any state (e.g. we cancel and re-send before the
 *     old order's ITCH D arrives; that D is then simply an order ahead of the new one).
 *   - gen_cur is incremented when the walk starts (spec: "gen_cur += 1, then write"), so an
 *     abandoned walk leaves only entries stamped with the current gen, which the next claim
 *     turns into before-us orders, exactly like any order added with no position live.
 *   - If our order is already gone (shares 0 in the mini array) when the claim completes,
 *     no position is opened: back to IDLE.
 *   - A fault (global, latched) abandons tracking and drops hold; the module goes quiet.
 */

module queue_position
  import tracker_pkg::*;
#(
    parameter int ACK_TIMEOUT   = 100000,
    parameter int CLAIM_TIMEOUT = 100000
) (
    input  logic               clk,
    input  logic               rst,
    input  delta_t             d,
    input  logic               d_valid,
    output logic               q_side,
    output logic [IDX_W-1:0]   q_idx,
    input  logic [LEVEL_W-1:0] q_shares,
    input  logic               q_hit,
    input  logic               send_valid,
    input  logic               send_side,
    input  logic [IDX_W-1:0]   send_idx,
    input  logic [31:0]        send_shares,
    input  ouch_evt_t          evt,
    input  logic               evt_valid,
    output logic [GEN_W-1:0]   gen_cur,
    output logic               setgen_valid,
    output logic [63:0]        setgen_ref,
    output logic [GEN_W-1:0]   setgen_gen,
    input  logic               setgen_ready,
    input  logic               pipe_empty,
    output logic               hold,
    output logic               in_flight,
    output logic               claimed,
    output logic [31:0]        shares_before,
    output logic [31:0]        shares_after,
    output logic [31:0]        our_remaining,
    input  logic               fault,
    output logic               fault_req,
    output fault_code_e        fault_code
);

  typedef enum logic [2:0] {
    S_IDLE,
    S_IN_FLIGHT,
    S_DRAIN,
    S_WALK,
    S_LIVE
  } state_e;

  state_e state;

  // Our order: the exchange ref from OUCH_ACCEPTED, and a cycle timer for both timeouts.
  logic [63:0] our_ref;
  logic        have_ref;
  logic [31:0] timer;
  logic [4:0]  claim_k;      // our slot in the mini array
  logic [5:0]  walk_j;       // next entry to setgen; 32 = past the end

  // Mini array: fills from slot 0 in arrival order; a cancelled entry keeps its slot.
  logic [63:0]       mini_ref    [MINI_N];
  logic [31:0]       mini_shares [MINI_N];
  logic [31:0]       mini_before [MINI_N];
  logic [MINI_N-1:0] mini_valid;
  logic [5:0]        mini_count;

  // ---------------------------------------------------------------------------
  // Stage A: the cycle a delta is on the input
  // ---------------------------------------------------------------------------
  logic              capturing;   // mini array is collecting adds
  logic              at_ours;     // delta changes the level at our side and index
  logic              acc_now;     // OUCH_ACCEPTED for our in-flight order this cycle
  logic              ref_known;
  logic [63:0]       cmp_ref;
  logic              mini_full;
  logic              append;
  logic              overflow;
  logic [MINI_N-1:0] d_match;     // delta ref == entry ref
  logic [MINI_N-1:0] ack_match;   // accepted ref == entry ref

  assign capturing = (state == S_IN_FLIGHT) || (state == S_DRAIN);
  assign at_ours   = d_valid && d.in_table && (d.side == q_side) && (d.idx == q_idx);
  assign acc_now   = evt_valid && (evt.kind == OUCH_ACCEPTED) && (state == S_IN_FLIGHT) &&
                     !have_ref;
  assign ref_known = acc_now || have_ref;
  // Bypass: an add can carry our ref in the very cycle the ack arrives.
  assign cmp_ref   = acc_now ? evt.order_ref : our_ref;
  assign mini_full = (mini_count == 6'(MINI_N));
  assign append    = capturing && at_ours && d.add && !send_valid;
  assign overflow  = append && mini_full;

  // Compares every mini array ref with the delta ref and with the accepted ref.
  // The entry written last cycle is already in the registers, so an E one cycle after
  // its A still matches; both results are registered before use.
  always_comb begin
    for (int j = 0; j < MINI_N; j++) begin
      d_match[j]   = mini_valid[j] && (mini_ref[j] == d.ref_num);
      ack_match[j] = mini_valid[j] && (mini_ref[j] == evt.order_ref);
    end
  end

  // ---------------------------------------------------------------------------
  // Stage B registers: the at-ours delta from last cycle and its compare results
  // ---------------------------------------------------------------------------
  logic              b_valid;
  logic              b_add;
  logic              b_exec;      // E or C
  logic              b_gone;
  logic              b_ref_eq;    // delta ref == our ref (or the ref accepted with it)
  logic              b_gen_cur;   // delta gen == gen_cur: behind us while live
  logic              b_appended;
  logic [4:0]        b_app_idx;
  logic [31:0]       b_shares;
  logic [MINI_N-1:0] b_match;
  logic [MINI_N-1:0] b_vmask;     // entries that existed when the delta arrived
  logic              a_valid;     // an ack was compared last cycle
  logic [MINI_N-1:0] a_match;

  // Tracks whether stage B holds a delta at our side and index.
  always_ff @(posedge clk) begin
    if (rst || fault || send_valid) begin
      b_valid <= 1'b0;
    end else begin
      b_valid <= at_ours && (capturing || state == S_LIVE);
    end
  end

  // Registers the delta fields and the wide compare results for stage B.
  always_ff @(posedge clk) begin
    b_add      <= d.add;
    b_exec     <= (d.mtype == "E") || (d.mtype == "C");
    b_gone     <= d.gone;
    b_shares   <= d.shares;
    b_ref_eq   <= ref_known && (d.ref_num == cmp_ref);
    b_gen_cur  <= (d.gen == gen_cur);
    b_appended <= append && !mini_full;
    b_app_idx  <= mini_count[4:0];
    b_match    <= d_match;
    b_vmask    <= mini_valid;
    a_match    <= ack_match;
  end

  // Latches our exchange ref from OUCH_ACCEPTED (ignored unless we are in flight).
  always_ff @(posedge clk) begin
    if (rst || fault || send_valid) begin
      have_ref <= 1'b0;
      our_ref  <= '0;
      a_valid  <= 1'b0;
    end else begin
      a_valid <= acc_now;
      if (acc_now) begin
        have_ref <= 1'b1;
        our_ref  <= evt.order_ref;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Stage B: shadow counters in the mini array (in flight and draining)
  // ---------------------------------------------------------------------------

  // Marks the entries behind the matched one (bit k set when some lower index matched).
  function automatic logic [MINI_N-1:0] behind_mask(input logic [MINI_N-1:0] m);
    logic seen;
    seen = 1'b0;
    for (int k = 0; k < MINI_N; k++) begin
      behind_mask[k] = seen;
      seen = seen | m[k];
    end
  endfunction

  // Turns a one-hot entry vector into its index.
  function automatic logic [4:0] onehot_index(input logic [MINI_N-1:0] v);
    onehot_index = '0;
    for (int k = 0; k < MINI_N; k++) begin
      if (v[k]) onehot_index = onehot_index | 5'(k);
    end
  endfunction

  logic              shadow_en;
  logic [MINI_N-1:0] sub_shares;  // entries whose own shares drop
  logic [MINI_N-1:0] sub_before;  // entries that had the order ahead of them
  logic              shadow_neg;

  assign shadow_en = b_valid && !b_add && capturing;

  // Picks which entries a minus delta changes and flags any that would go negative.
  // A ref that matches no entry belongs to an order older than all of them.
  always_comb begin
    sub_shares = shadow_en ? b_match : '0;
    sub_before = '0;
    if (shadow_en) sub_before = b_vmask & ((|b_match) ? behind_mask(b_match) : '1);
    shadow_neg = 1'b0;
    for (int j = 0; j < MINI_N; j++) begin
      if (sub_shares[j] && (mini_shares[j] < b_shares)) shadow_neg = 1'b1;
      if (sub_before[j] && (mini_before[j] < b_shares)) shadow_neg = 1'b1;
    end
  end

  // ---------------------------------------------------------------------------
  // Claim, drain and walk control
  // ---------------------------------------------------------------------------
  logic       pend_claim;   // the add carrying our (already known) ref was just appended
  logic       ack_claim;    // the accepted ref was already in the mini array
  logic       claim_now;
  logic [4:0] claim_slot;
  logic       drained;
  logic       ours_gone_early;
  logic       walk_more;
  logic       walk_done;
  logic       mini_clear;

  assign pend_claim = b_valid && b_add && b_appended && b_ref_eq;
  assign ack_claim  = a_valid && (|a_match);
  assign claim_now  = (state == S_IN_FLIGHT) && (pend_claim || ack_claim);
  assign claim_slot = pend_claim ? b_app_idx : onehot_index(a_match);
  // No delta on the input, none left in stage B, none left in the hashmap.
  assign drained         = pipe_empty && !d_valid && !b_valid;
  assign ours_gone_early = (mini_shares[claim_k] == '0);
  assign walk_more       = !walk_j[5] && mini_valid[walk_j[4:0]];
  assign walk_done       = (state == S_WALK) && !walk_more;
  assign mini_clear      = send_valid || walk_done ||
                           ((state == S_DRAIN) && drained && ours_gone_early);

  // Setgen requests come straight from the walk registers; the hashmap acts on valid&&ready.
  assign setgen_valid = (state == S_WALK) && walk_more;
  assign setgen_ref   = mini_ref[walk_j[4:0]];
  assign setgen_gen   = gen_cur;

  // Appends adds at our price and applies the shadow updates; clears on a new order/claim.
  always_ff @(posedge clk) begin
    if (rst || fault || mini_clear) begin
      mini_valid <= '0;
      mini_count <= '0;
    end else begin
      for (int j = 0; j < MINI_N; j++) begin
        if (sub_shares[j]) mini_shares[j] <= mini_shares[j] - b_shares;
        if (sub_before[j]) mini_before[j] <= mini_before[j] - b_shares;
      end
      // The appended slot was invalid when any stage-B delta arrived, so no write clashes.
      if (append && !mini_full) begin
        mini_ref[mini_count[4:0]]    <= d.ref_num;
        mini_shares[mini_count[4:0]] <= d.shares;
        // Choice: the spec says our price is always inside the window, so q_hit is not
        // checked here; q_shares is the level just before this add.
        mini_before[mini_count[4:0]] <= 32'(q_shares);
        mini_valid[mini_count[4:0]]  <= 1'b1;
        mini_count                   <= mini_count + 6'd1;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Stage B: live counters
  // ---------------------------------------------------------------------------
  logic        live_en;
  logic        live_ours;
  logic        live_add_behind;
  logic        live_minus_behind;
  logic        live_minus_ahead;
  logic        live_neg;
  logic        exec_behind;
  logic [32:0] ours_diff;
  logic [32:0] before_diff;
  logic [32:0] after_diff;

  assign live_en           = b_valid && (state == S_LIVE);
  assign live_ours         = live_en && b_ref_eq;
  assign live_add_behind   = live_en && !b_ref_eq && b_add;
  // gen == gen_cur while live means the order arrived after our claim: behind us.
  assign live_minus_behind = live_en && !b_ref_eq && !b_add && b_gen_cur;
  assign live_minus_ahead  = live_en && !b_ref_eq && !b_add && !b_gen_cur;
  assign ours_diff         = {1'b0, our_remaining} - {1'b0, b_shares};
  assign before_diff       = {1'b0, shares_before} - {1'b0, b_shares};
  assign after_diff        = {1'b0, shares_after} - {1'b0, b_shares};
  assign live_neg          = (live_ours && !b_add && ours_diff[32]) ||
                             (live_minus_behind && after_diff[32]) ||
                             (live_minus_ahead && before_diff[32]);
  // Executions hit the front of the queue, never an order behind us.
  assign exec_behind       = live_minus_behind && b_exec;

  // Runs the order state machine, the timers, the claim and the live counters.
  always_ff @(posedge clk) begin
    if (rst || fault) begin
      state         <= S_IDLE;
      hold          <= 1'b0;
      timer         <= '0;
      claim_k       <= '0;
      walk_j        <= '0;
      shares_before <= '0;
      shares_after  <= '0;
      our_remaining <= '0;
      if (rst) begin
        gen_cur <= GEN_W'(1);
        q_side  <= 1'b0;
        q_idx   <= '0;
      end
    end else if (send_valid) begin
      // Choice: a new order restarts tracking from any state.
      state         <= S_IN_FLIGHT;
      hold          <= 1'b0;
      timer         <= '0;
      q_side        <= send_side;
      q_idx         <= send_idx;
      shares_before <= '0;
      shares_after  <= '0;
      our_remaining <= '0;
    end else begin
      case (state)
        S_IN_FLIGHT: begin
          // ACK_TIMEOUT counts from send, CLAIM_TIMEOUT from the ack.
          timer <= acc_now ? '0 : timer + 32'd1;
          if (claim_now) begin
            state   <= S_DRAIN;
            hold    <= 1'b1;
            claim_k <= claim_slot;
          end
        end
        S_DRAIN: begin
          if (drained) begin
            if (ours_gone_early) begin
              // Choice: our order left the book before the claim finished; nothing to track.
              state <= S_IDLE;
              hold  <= 1'b0;
            end else begin
              shares_before <= mini_before[claim_k];
              our_remaining <= mini_shares[claim_k];
              shares_after  <= '0;
              gen_cur       <= gen_cur + GEN_W'(1);
              walk_j        <= {1'b0, claim_k} + 6'd1;
              state         <= S_WALK;
            end
          end
        end
        S_WALK: begin
          if (!walk_more) begin
            state <= S_LIVE;
            hold  <= 1'b0;
          end else if (setgen_ready) begin
            shares_after <= shares_after + mini_shares[walk_j[4:0]];
            walk_j       <= walk_j + 6'd1;
          end
        end
        S_LIVE: begin
          if (live_ours && !b_add) our_remaining <= ours_diff[31:0];
          if (live_add_behind) shares_after <= shares_after + b_shares;
          if (live_minus_behind) shares_after <= after_diff[31:0];
          if (live_minus_ahead) shares_before <= before_diff[31:0];
          if (live_ours && b_gone) begin
            state         <= S_IDLE;
            shares_before <= '0;
            shares_after  <= '0;
            our_remaining <= '0;
          end
        end
        default: ;
      endcase
    end
  end

  assign in_flight = capturing || (state == S_WALK);
  assign claimed   = (state == S_LIVE);

  // ---------------------------------------------------------------------------
  // Sanity checks and faults
  // ---------------------------------------------------------------------------
  logic [33:0] id_sum;
  logic        id_bad;
  logic        ack_timeout;
  logic        claim_timeout;

  assign id_sum = {2'b0, shares_before} + {2'b0, our_remaining} + {2'b0, shares_after};
  assign ack_timeout   = (state == S_IN_FLIGHT) && !have_ref && (timer >= 32'(ACK_TIMEOUT));
  assign claim_timeout = (state == S_IN_FLIGHT) && have_ref && (timer >= 32'(CLAIM_TIMEOUT));

  // Registers the queue identity compare. The level absorbs a delta one cycle before our
  // counters do (stage B), so compare only when stage B holds no delta at our price.
  always_ff @(posedge clk) begin
    if (rst || fault) begin
      id_bad <= 1'b0;
    end else begin
      id_bad <= (state == S_LIVE) && q_hit && !b_valid && (id_sum != 34'(q_shares));
    end
  end

  // Raises fault_req with the first matching code while no global fault is latched.
  always_ff @(posedge clk) begin
    if (rst || fault) begin
      fault_req  <= 1'b0;
      fault_code <= FC_NONE;
    end else begin
      fault_req <= 1'b1;
      if (overflow)                    fault_code <= FC_MINI_OVERFLOW;
      else if (ack_timeout)            fault_code <= FC_ACK_TIMEOUT;
      else if (claim_timeout)          fault_code <= FC_CLAIM_TIMEOUT;
      else if (shadow_neg || live_neg) fault_code <= FC_NEGATIVE;
      else if (exec_behind)            fault_code <= FC_EXEC_BEHIND;
      else if (id_bad)                 fault_code <= FC_QUEUE_IDENTITY;
      else begin
        fault_req  <= 1'b0;
        fault_code <= FC_NONE;
      end
    end
  end

  // Order token/price, send_shares and the delta's timestamp/price are not needed here.
  logic unused_ok;
  assign unused_ok = ^{send_shares, evt.token, evt.shares, evt.price, d.ts, d.price};

endmodule
