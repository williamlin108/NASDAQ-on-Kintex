`timescale 1ns / 1ps
/*
 * Symmetric 0+ queue-scalping HFT strategy FSM for Kintex UltraScale+ (156.25 MHz).
 * Joins 1-tick BBO queues on flow acceleration, targets +1 tick profit, and executes
 * atomic OUCH Replace-IOC 0-tick scratches or IOC stop-outs when queue cushion erodes.
 */

module decision_matrix
  import hft_pkg::*;
#(
  parameter logic [31:0]        DEFAULT_LOT_SHARES    = 32'd100,
  parameter logic [31:0]        CFG_MAX_AHEAD         = 32'd200,
  parameter logic [31:0]        CFG_TOO_DEEP          = 32'd500,
  parameter logic [31:0]        CFG_MIN_BACKING       = 32'd300,
  parameter logic [31:0]        CFG_SCRATCH_MIN       = 32'd200,
  parameter logic signed [31:0] CFG_ENTRY_FLOW        = 32'sd100,
  parameter logic signed [31:0] CFG_TOXIC_FLOW        = 32'sd300,
  parameter int unsigned        CFG_BUILD_TIMEOUT_CYC = 15625,
  parameter int unsigned        CFG_COOLDOWN_CYC      = 1562
) (
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic                  trading_enable_i,
  input  logic                  trading_halted_i,
  input  logic [31:0]           cfg_base_price_i,
  input  bbo_queue_t            bbo_i,
  input  vol_signal_t           vol_sig_i,
  output logic [PRICE_BITS-1:0] query_price_idx_o,
  output logic                  order_sent_valid_o,
  output side_e                 order_sent_side_o,
  output logic [PRICE_BITS-1:0] order_sent_price_idx_o,
  output logic [31:0]           order_sent_shares_o,
  output logic                  order_clear_o,
  output ouch_tx_cmd_t          ouch_tx_o,
  input  logic                  ouch_tx_ready_i,
  input  ouch_rx_evt_t          ouch_rx_i,
  output trader_state_e         state_o,
  output logic signed [31:0]    position_shares_o,
  output logic [31:0]           trades_won_o,
  output logic [31:0]           trades_scratched_o,
  output logic [31:0]           trades_stopped_o
);

  logic [31:0]           next_token;
  logic [31:0]           active_token;
  logic [31:0]           replace_token;
  side_e                 entry_side;
  logic [PRICE_BITS-1:0] entry_price_idx;
  logic [31:0]           order_rem_shares;
  logic [31:0]           build_timer;
  logic [31:0]           cooldown_cnt;
  logic                  stop_retry_pending;
  logic                  orig_exit_canceled;
  ouch_tx_cmd_t          pending_tx_q;

  /* Continuously query book depth at our entry price so scratch cushion is live. */
  assign query_price_idx_o = entry_price_idx;

  wire _unused_ok = &{1'b0,
                      bbo_i.my_order_side,
                      bbo_i.my_order_idx,
                      vol_sig_i.rolling_buy_vol,
                      vol_sig_i.rolling_sell_vol,
                      ouch_rx_i.order_ref,
                      ouch_rx_i.exec_price,
                      1'b0};

  /* Return the unsigned magnitude of a signed share position without multipliers. */
  function automatic logic [31:0] abs_shares(input logic signed [31:0] pos);
    return (pos >= 32'sd0) ? 32'(pos) : 32'(-pos);
  endfunction

  /* Build a complete OUCH TX command struct with raw ITCH Price(4) conversion. */
  function automatic ouch_tx_cmd_t make_ouch_cmd(
    input ouch_cmd_e             cmd,
    input side_e                 side,
    input logic [PRICE_BITS-1:0] price_idx,
    input logic [31:0]           base_price,
    input logic [31:0]           shares,
    input logic [31:0]           orig_tok,
    input logic [31:0]           new_tok
  );
    ouch_tx_cmd_t c;
    c.valid      = 1'b1;
    c.cmd        = cmd;
    c.side       = side;
    c.price_idx  = price_idx;
    c.price      = idx_to_price(price_idx, base_price);
    c.shares     = shares;
    c.orig_token = orig_tok;
    c.new_token  = new_tok;
    return c;
  endfunction

  /* Check that the BBO has a valid 1-tick spread with room for +/-1 tick exits. */
  function automatic logic is_tight_safe_bbo(
    input logic                  bid_valid,
    input logic                  ask_valid,
    input logic [PRICE_BITS-1:0] best_bid_idx,
    input logic [PRICE_BITS-1:0] best_ask_idx
  );
    return bid_valid && ask_valid &&
           ({1'b0, best_ask_idx} == ({1'b0, best_bid_idx} + 11'd1)) &&
           (best_bid_idx > 10'd0) &&
           ({22'd0, best_ask_idx} < (NUM_PRICE_LEVELS - 1));
  endfunction

  /* Check Long 0+ entry criteria for joining the best bid. */
  function automatic logic can_enter_long(
    input logic [31:0]        best_bid_shares,
    input logic [31:0]        best_ask_shares,
    input logic signed [31:0] net_flow,
    input logic signed [31:0] dv_buy
  );
    logic [33:0] ask_cap;
    ask_cap = ({2'b00, best_bid_shares} << 2) + 34'd400;
    return (best_bid_shares <= CFG_MAX_AHEAD) &&
           (net_flow >= CFG_ENTRY_FLOW) &&
           (dv_buy >= 32'sd0) &&
           ({2'b00, best_ask_shares} <= ask_cap);
  endfunction

  /* Check Short 0+ entry criteria for joining the best ask. */
  function automatic logic can_enter_short(
    input logic [31:0]        best_bid_shares,
    input logic [31:0]        best_ask_shares,
    input logic signed [31:0] net_flow,
    input logic signed [31:0] dv_sell
  );
    logic [33:0] bid_cap;
    bid_cap = ({2'b00, best_ask_shares} << 2) + 34'd400;
    return (best_ask_shares <= CFG_MAX_AHEAD) &&
           (net_flow <= -CFG_ENTRY_FLOW) &&
           (dv_sell >= 32'sd0) &&
           ({2'b00, best_bid_shares} <= bid_cap);
  endfunction

  /* Check abandon triggers while resting an unfilled entry limit order. */
  function automatic logic should_cancel_entry(
    input logic               halted,
    input side_e              ent_side,
    input logic [31:0]        timer_val,
    input logic               my_order_active,
    input logic [31:0]        my_shares_before,
    input logic [31:0]        my_shares_after,
    input logic signed [31:0] net_flow
  );
    logic beat_in_queue;
    logic weak_backing;
    logic toxic_flow;
    beat_in_queue = my_order_active && (my_shares_before > CFG_TOO_DEEP);
    weak_backing  = (timer_val >= CFG_BUILD_TIMEOUT_CYC) &&
                    (my_shares_after < CFG_MIN_BACKING);
    toxic_flow    = (ent_side == SIDE_BID) ? (net_flow <= -CFG_TOXIC_FLOW)
                                           : (net_flow >= CFG_TOXIC_FLOW);
    return halted || beat_in_queue || weak_backing || toxic_flow;
  endfunction

  /* Check 0-tick scratch triggers while seeking +1 tick profit on an open position. */
  function automatic logic should_scratch_exit(
    input logic                  halted,
    input side_e                 ent_side,
    input logic [PRICE_BITS-1:0] ent_idx,
    input logic                  bid_valid,
    input logic [PRICE_BITS-1:0] best_bid_idx,
    input logic                  ask_valid,
    input logic [PRICE_BITS-1:0] best_ask_idx,
    input logic [31:0]           queried_bid_shares,
    input logic [31:0]           queried_ask_shares,
    input logic signed [31:0]    net_flow
  );
    logic [31:0] cushion;
    logic        adverse_long;
    logic        adverse_short;
    cushion       = (ent_side == SIDE_BID) ? queried_bid_shares : queried_ask_shares;
    adverse_long  = (ent_side == SIDE_BID) &&
                    (!bid_valid || (best_bid_idx < ent_idx) ||
                     (net_flow <= -CFG_TOXIC_FLOW));
    adverse_short = (ent_side == SIDE_ASK) &&
                    (!ask_valid || (best_ask_idx > ent_idx) ||
                     (net_flow >= CFG_TOXIC_FLOW));
    return halted || (cushion <= CFG_SCRATCH_MIN) || adverse_long || adverse_short;
  endfunction

  /* Clamp executed share count to remaining open shares with safe 0-exec fallback. */
  function automatic logic [31:0] clamp_fill_qty(
    input logic [31:0] rx_exec_shares,
    input logic [31:0] max_shares
  );
    if ((rx_exec_shares == 32'd0) || (rx_exec_shares >= max_shares)) begin
      return max_shares;
    end
    return rx_exec_shares;
  endfunction

  logic                  tx_can_issue;
  logic                  tx_idle;
  side_e                 exit_side_w;
  logic [PRICE_BITS-1:0] profit_idx_w;
  logic [PRICE_BITS-1:0] stop_idx_w;
  logic                  opp_bbo_valid_w;
  logic [PRICE_BITS-1:0] opp_bbo_idx_w;
  logic [31:0]           cur_abs_pos_w;
  logic [31:0]           entry_fill_qty_w;
  logic signed [31:0]    entry_next_pos_w;
  logic [31:0]           entry_next_abs_w;
  logic [31:0]           exit_fill_qty_w;
  logic signed [31:0]    exit_next_pos_w;
  logic [31:0]           exit_next_abs_w;
  ouch_tx_cmd_t          profit_exit_cmd_w;
  ouch_tx_cmd_t          stop_exit_cmd_w;
  ouch_tx_cmd_t          retry_stop_cmd_w;

  always_comb begin
    tx_can_issue      = (!ouch_tx_o.valid || ouch_tx_ready_i) && !pending_tx_q.valid;
    tx_idle           = !ouch_tx_o.valid && !pending_tx_q.valid;
    exit_side_w       = (entry_side == SIDE_BID) ? SIDE_ASK : SIDE_BID;
    profit_idx_w      = (entry_side == SIDE_BID) ? (entry_price_idx + 10'd1)
                                                 : (entry_price_idx - 10'd1);
    stop_idx_w        = (entry_side == SIDE_BID)
                        ? ((entry_price_idx > 10'd0) ? (entry_price_idx - 10'd1) : 10'd0)
                        : ((entry_price_idx < 10'd1023) ? (entry_price_idx + 10'd1) : 10'd1023);
    opp_bbo_valid_w   = (entry_side == SIDE_BID) ? bbo_i.bid_valid    : bbo_i.ask_valid;
    opp_bbo_idx_w     = (entry_side == SIDE_BID) ? bbo_i.best_bid_idx : bbo_i.best_ask_idx;

    cur_abs_pos_w     = abs_shares(position_shares_o);
    entry_fill_qty_w  = clamp_fill_qty(ouch_rx_i.exec_shares, order_rem_shares);
    entry_next_pos_w  = (entry_side == SIDE_BID)
                        ? (position_shares_o + $signed(entry_fill_qty_w))
                        : (position_shares_o - $signed(entry_fill_qty_w));
    entry_next_abs_w  = abs_shares(entry_next_pos_w);

    exit_fill_qty_w   = clamp_fill_qty(ouch_rx_i.exec_shares, cur_abs_pos_w);
    exit_next_pos_w   = (entry_side == SIDE_BID)
                        ? (position_shares_o - $signed(exit_fill_qty_w))
                        : (position_shares_o + $signed(exit_fill_qty_w));
    exit_next_abs_w   = abs_shares(exit_next_pos_w);

    profit_exit_cmd_w = make_ouch_cmd(
      OUCH_CMD_ENTER_LIMIT, exit_side_w, profit_idx_w,
      cfg_base_price_i, entry_next_abs_w, 32'd0, next_token
    );
    stop_exit_cmd_w   = make_ouch_cmd(
      OUCH_CMD_ENTER_IOC, exit_side_w, stop_idx_w,
      cfg_base_price_i, cur_abs_pos_w, 32'd0, next_token
    );
    retry_stop_cmd_w  = make_ouch_cmd(
      OUCH_CMD_ENTER_IOC, exit_side_w, opp_bbo_idx_w,
      cfg_base_price_i, cur_abs_pos_w, 32'd0, next_token
    );
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      next_token             <= 32'd1;
      active_token           <= 32'd0;
      replace_token          <= 32'd0;
      entry_side             <= SIDE_BID;
      entry_price_idx        <= '0;
      order_rem_shares       <= 32'd0;
      build_timer            <= 32'd0;
      cooldown_cnt           <= 32'd0;
      stop_retry_pending     <= 1'b0;
      orig_exit_canceled     <= 1'b0;
      pending_tx_q           <= '0;
      order_sent_valid_o     <= 1'b0;
      order_sent_side_o      <= SIDE_BID;
      order_sent_price_idx_o <= '0;
      order_sent_shares_o    <= 32'd0;
      order_clear_o          <= 1'b0;
      ouch_tx_o              <= '0;
      state_o                <= FSM_IDLE;
      position_shares_o      <= 32'sd0;
      trades_won_o           <= 32'd0;
      trades_scratched_o     <= 32'd0;
      trades_stopped_o       <= 32'd0;
    end else begin
      order_sent_valid_o <= 1'b0;
      order_clear_o      <= 1'b0;

      // Advance valid/ready TX pipeline before any state transition enqueues a new command.
      if (ouch_tx_o.valid && ouch_tx_ready_i) begin
        if (pending_tx_q.valid) begin
          ouch_tx_o    <= pending_tx_q;
          pending_tx_q <= '0;
        end else begin
          ouch_tx_o.valid <= 1'b0;
        end
      end

      if (cooldown_cnt > 32'd0) begin
        cooldown_cnt <= cooldown_cnt - 32'd1;
      end

      case (state_o)
        FSM_IDLE: begin
          if (trading_halted_i) begin
            state_o <= FSM_HALTED;
          end else if (trading_enable_i && (cooldown_cnt == 32'd0) && tx_can_issue &&
                       is_tight_safe_bbo(bbo_i.bid_valid, bbo_i.ask_valid,
                                         bbo_i.best_bid_idx, bbo_i.best_ask_idx)) begin
            if (can_enter_long(bbo_i.best_bid_shares, bbo_i.best_ask_shares,
                               vol_sig_i.net_flow, vol_sig_i.dv_buy)) begin
              entry_side             <= SIDE_BID;
              entry_price_idx        <= bbo_i.best_bid_idx;
              active_token           <= next_token;
              next_token             <= next_token + 32'd1;
              order_rem_shares       <= DEFAULT_LOT_SHARES;
              build_timer            <= 32'd0;
              order_sent_valid_o     <= 1'b1;
              order_sent_side_o      <= SIDE_BID;
              order_sent_price_idx_o <= bbo_i.best_bid_idx;
              order_sent_shares_o    <= DEFAULT_LOT_SHARES;
              ouch_tx_o <= make_ouch_cmd(
                OUCH_CMD_ENTER_LIMIT, SIDE_BID, bbo_i.best_bid_idx,
                cfg_base_price_i, DEFAULT_LOT_SHARES, 32'd0, next_token
              );
              state_o <= FSM_JOINING;
            end else if (can_enter_short(bbo_i.best_bid_shares, bbo_i.best_ask_shares,
                                         vol_sig_i.net_flow, vol_sig_i.dv_sell)) begin
              entry_side             <= SIDE_ASK;
              entry_price_idx        <= bbo_i.best_ask_idx;
              active_token           <= next_token;
              next_token             <= next_token + 32'd1;
              order_rem_shares       <= DEFAULT_LOT_SHARES;
              build_timer            <= 32'd0;
              order_sent_valid_o     <= 1'b1;
              order_sent_side_o      <= SIDE_ASK;
              order_sent_price_idx_o <= bbo_i.best_ask_idx;
              order_sent_shares_o    <= DEFAULT_LOT_SHARES;
              ouch_tx_o <= make_ouch_cmd(
                OUCH_CMD_ENTER_LIMIT, SIDE_ASK, bbo_i.best_ask_idx,
                cfg_base_price_i, DEFAULT_LOT_SHARES, 32'd0, next_token
              );
              state_o <= FSM_JOINING;
            end
          end
        end

        FSM_JOINING: begin
          // Only tick the join watchdog after our ENTER_LIMIT handshake has left TX.
          if (tx_idle && (build_timer < 32'hFFFF_FFFF)) begin
            build_timer <= build_timer + 32'd1;
          end

          if (ouch_rx_i.valid && (ouch_rx_i.token == active_token)) begin
            case (ouch_rx_i.evt)
              OUCH_EVT_ACCEPTED: begin
                build_timer <= 32'd0;
                state_o     <= FSM_RESTING_ENTRY;
              end

              OUCH_EVT_EXECUTED: begin
                position_shares_o <= entry_next_pos_w;
                if (entry_fill_qty_w >= order_rem_shares) begin
                  order_clear_o    <= 1'b1;
                  order_rem_shares <= entry_next_abs_w;
                  active_token     <= next_token;
                  next_token       <= next_token + 32'd1;
                  if (!ouch_tx_o.valid || ouch_tx_ready_i) begin
                    ouch_tx_o <= profit_exit_cmd_w;
                  end else begin
                    pending_tx_q <= profit_exit_cmd_w;
                  end
                  state_o <= FSM_SEEKING_PROFIT;
                end else begin
                  order_rem_shares <= order_rem_shares - entry_fill_qty_w;
                  build_timer      <= 32'd0;
                  state_o          <= FSM_RESTING_ENTRY;
                end
              end

              OUCH_EVT_CANCELED,
              OUCH_EVT_REJECTED: begin
                order_clear_o <= 1'b1;
                if (position_shares_o != 32'sd0) begin
                  order_rem_shares   <= cur_abs_pos_w;
                  active_token       <= next_token;
                  next_token         <= next_token + 32'd1;
                  stop_retry_pending <= 1'b0;
                  if (!ouch_tx_o.valid || ouch_tx_ready_i) begin
                    ouch_tx_o <= stop_exit_cmd_w;
                  end else begin
                    pending_tx_q <= stop_exit_cmd_w;
                  end
                  state_o <= FSM_FLATTEN_STOP;
                end else begin
                  cooldown_cnt <= CFG_COOLDOWN_CYC;
                  state_o      <= FSM_IDLE;
                end
              end

              default: begin end
            endcase
          end else if (tx_idle && (build_timer >= CFG_BUILD_TIMEOUT_CYC)) begin
            order_clear_o <= 1'b1;
            if (position_shares_o != 32'sd0) begin
              order_rem_shares   <= cur_abs_pos_w;
              active_token       <= next_token;
              next_token         <= next_token + 32'd1;
              stop_retry_pending <= 1'b0;
              ouch_tx_o          <= stop_exit_cmd_w;
              state_o            <= FSM_FLATTEN_STOP;
            end else begin
              cooldown_cnt <= CFG_COOLDOWN_CYC;
              state_o      <= FSM_IDLE;
            end
          end
        end

        FSM_RESTING_ENTRY: begin
          if (build_timer < 32'hFFFF_FFFF) begin
            build_timer <= build_timer + 32'd1;
          end

          if (ouch_rx_i.valid && (ouch_rx_i.token == active_token)) begin
            case (ouch_rx_i.evt)
              OUCH_EVT_EXECUTED: begin
                position_shares_o <= entry_next_pos_w;
                if (entry_fill_qty_w >= order_rem_shares) begin
                  order_clear_o    <= 1'b1;
                  order_rem_shares <= entry_next_abs_w;
                  active_token     <= next_token;
                  next_token       <= next_token + 32'd1;
                  if (!ouch_tx_o.valid || ouch_tx_ready_i) begin
                    ouch_tx_o <= profit_exit_cmd_w;
                  end else begin
                    pending_tx_q <= profit_exit_cmd_w;
                  end
                  state_o <= FSM_SEEKING_PROFIT;
                end else begin
                  order_rem_shares <= order_rem_shares - entry_fill_qty_w;
                end
              end

              OUCH_EVT_CANCELED,
              OUCH_EVT_REJECTED: begin
                order_clear_o <= 1'b1;
                if (position_shares_o != 32'sd0) begin
                  order_rem_shares   <= cur_abs_pos_w;
                  active_token       <= next_token;
                  next_token         <= next_token + 32'd1;
                  stop_retry_pending <= 1'b0;
                  if (!ouch_tx_o.valid || ouch_tx_ready_i) begin
                    ouch_tx_o <= stop_exit_cmd_w;
                  end else begin
                    pending_tx_q <= stop_exit_cmd_w;
                  end
                  state_o <= FSM_FLATTEN_STOP;
                end else begin
                  cooldown_cnt <= CFG_COOLDOWN_CYC;
                  state_o      <= FSM_IDLE;
                end
              end

              default: begin end
            endcase
          end else if (tx_can_issue && should_cancel_entry(
                         trading_halted_i, entry_side, build_timer,
                         bbo_i.my_order_active, bbo_i.my_shares_before,
                         bbo_i.my_shares_after, vol_sig_i.net_flow)) begin
            ouch_tx_o <= make_ouch_cmd(
              OUCH_CMD_CANCEL, entry_side, entry_price_idx,
              cfg_base_price_i, 32'd0, active_token, 32'd0
            );
            state_o <= FSM_CANCEL_PENDING;
          end
        end

        FSM_CANCEL_PENDING: begin
          if (ouch_rx_i.valid && (ouch_rx_i.token == active_token)) begin
            case (ouch_rx_i.evt)
              OUCH_EVT_CANCELED,
              OUCH_EVT_REJECTED: begin
                order_clear_o <= 1'b1;
                if (position_shares_o != 32'sd0) begin
                  order_rem_shares   <= cur_abs_pos_w;
                  active_token       <= next_token;
                  next_token         <= next_token + 32'd1;
                  stop_retry_pending <= 1'b0;
                  if (!ouch_tx_o.valid || ouch_tx_ready_i) begin
                    ouch_tx_o <= stop_exit_cmd_w;
                  end else begin
                    pending_tx_q <= stop_exit_cmd_w;
                  end
                  state_o <= FSM_FLATTEN_STOP;
                end else begin
                  cooldown_cnt <= CFG_COOLDOWN_CYC;
                  state_o      <= FSM_IDLE;
                end
              end

              OUCH_EVT_EXECUTED: begin
                position_shares_o <= entry_next_pos_w;
                if (entry_fill_qty_w >= order_rem_shares) begin
                  order_clear_o    <= 1'b1;
                  order_rem_shares <= entry_next_abs_w;
                  active_token     <= next_token;
                  next_token       <= next_token + 32'd1;
                  if (!ouch_tx_o.valid || ouch_tx_ready_i) begin
                    ouch_tx_o <= profit_exit_cmd_w;
                  end else begin
                    pending_tx_q <= profit_exit_cmd_w;
                  end
                  state_o <= FSM_SEEKING_PROFIT;
                end else begin
                  order_rem_shares <= order_rem_shares - entry_fill_qty_w;
                end
              end

              default: begin end
            endcase
          end
        end

        FSM_SEEKING_PROFIT: begin
          if (ouch_rx_i.valid && (ouch_rx_i.token == active_token)) begin
            case (ouch_rx_i.evt)
              OUCH_EVT_EXECUTED: begin
                position_shares_o <= exit_next_pos_w;
                if (exit_next_pos_w == 32'sd0) begin
                  trades_won_o  <= trades_won_o + 32'd1;
                  order_clear_o <= 1'b1;
                  cooldown_cnt  <= CFG_COOLDOWN_CYC;
                  state_o       <= FSM_IDLE;
                end else begin
                  order_rem_shares <= exit_next_abs_w;
                end
              end

              OUCH_EVT_CANCELED,
              OUCH_EVT_REJECTED: begin
                order_clear_o <= 1'b1;
                if (position_shares_o != 32'sd0) begin
                  order_rem_shares   <= cur_abs_pos_w;
                  active_token       <= next_token;
                  next_token         <= next_token + 32'd1;
                  stop_retry_pending <= 1'b0;
                  if (!ouch_tx_o.valid || ouch_tx_ready_i) begin
                    ouch_tx_o <= stop_exit_cmd_w;
                  end else begin
                    pending_tx_q <= stop_exit_cmd_w;
                  end
                  state_o <= FSM_FLATTEN_STOP;
                end else begin
                  cooldown_cnt <= CFG_COOLDOWN_CYC;
                  state_o      <= FSM_IDLE;
                end
              end

              default: begin end
            endcase
          end else if (tx_idle && should_scratch_exit(
                         trading_halted_i, entry_side, entry_price_idx,
                         bbo_i.bid_valid, bbo_i.best_bid_idx,
                         bbo_i.ask_valid, bbo_i.best_ask_idx,
                         bbo_i.queried_bid_shares, bbo_i.queried_ask_shares,
                         vol_sig_i.net_flow)) begin
            // Preserve active_token alongside replace_token to catch race +1 tick wins.
            replace_token      <= next_token;
            next_token         <= next_token + 32'd1;
            build_timer        <= 32'd0;
            orig_exit_canceled <= 1'b0;
            ouch_tx_o <= make_ouch_cmd(
              OUCH_CMD_REPLACE_IOC, exit_side_w, entry_price_idx,
              cfg_base_price_i, cur_abs_pos_w, active_token, next_token
            );
            state_o <= FSM_SCRATCHING;
          end
        end

        FSM_SCRATCHING: begin
          if (tx_idle && (build_timer < 32'hFFFF_FFFF)) begin
            build_timer <= build_timer + 32'd1;
          end

          if (ouch_rx_i.valid) begin
            if ((ouch_rx_i.evt == OUCH_EVT_EXECUTED) &&
                ((ouch_rx_i.token == active_token) || (ouch_rx_i.token == replace_token))) begin
              position_shares_o <= exit_next_pos_w;
              if (exit_next_pos_w == 32'sd0) begin
                if (ouch_rx_i.token == active_token) begin
                  trades_won_o <= trades_won_o + 32'd1;
                end else begin
                  trades_scratched_o <= trades_scratched_o + 32'd1;
                end
                order_clear_o <= 1'b1;
                cooldown_cnt  <= CFG_COOLDOWN_CYC;
                state_o       <= FSM_IDLE;
              end else begin
                order_rem_shares <= exit_next_abs_w;
              end
            end else if (((ouch_rx_i.evt == OUCH_EVT_CANCELED) &&
                          (ouch_rx_i.token == replace_token)) ||
                         ((ouch_rx_i.evt == OUCH_EVT_REJECTED) &&
                          ((ouch_rx_i.token == replace_token) ||
                           (ouch_rx_i.token == active_token)))) begin
              order_clear_o <= 1'b1;
              if (position_shares_o != 32'sd0) begin
                order_rem_shares   <= cur_abs_pos_w;
                active_token       <= next_token;
                next_token         <= next_token + 32'd1;
                stop_retry_pending <= 1'b0;
                if (!ouch_tx_o.valid || ouch_tx_ready_i) begin
                  ouch_tx_o <= stop_exit_cmd_w;
                end else begin
                  pending_tx_q <= stop_exit_cmd_w;
                end
                state_o <= FSM_FLATTEN_STOP;
              end else begin
                cooldown_cnt <= CFG_COOLDOWN_CYC;
                state_o      <= FSM_IDLE;
              end
            end else if ((ouch_rx_i.evt == OUCH_EVT_CANCELED) &&
                         (ouch_rx_i.token == active_token)) begin
              // Allow a trailing replace_token event when exchange cancels orig_token first.
              orig_exit_canceled <= 1'b1;
              build_timer        <= 32'd0;
            end
          end else if (orig_exit_canceled && tx_idle &&
                       (build_timer >= CFG_BUILD_TIMEOUT_CYC)) begin
            order_clear_o <= 1'b1;
            if (position_shares_o != 32'sd0) begin
              order_rem_shares   <= cur_abs_pos_w;
              active_token       <= next_token;
              next_token         <= next_token + 32'd1;
              stop_retry_pending <= 1'b0;
              ouch_tx_o          <= stop_exit_cmd_w;
              state_o            <= FSM_FLATTEN_STOP;
            end else begin
              cooldown_cnt <= CFG_COOLDOWN_CYC;
              state_o      <= FSM_IDLE;
            end
          end
        end

        FSM_FLATTEN_STOP: begin
          if (ouch_rx_i.valid && (ouch_rx_i.token == active_token)) begin
            case (ouch_rx_i.evt)
              OUCH_EVT_EXECUTED: begin
                position_shares_o <= exit_next_pos_w;
                if (exit_next_pos_w == 32'sd0) begin
                  trades_stopped_o   <= trades_stopped_o + 32'd1;
                  order_clear_o      <= 1'b1;
                  cooldown_cnt       <= CFG_COOLDOWN_CYC;
                  stop_retry_pending <= 1'b0;
                  state_o            <= FSM_IDLE;
                end else begin
                  order_rem_shares <= exit_next_abs_w;
                end
              end

              OUCH_EVT_CANCELED,
              OUCH_EVT_REJECTED: begin
                order_clear_o <= 1'b1;
                if (position_shares_o == 32'sd0) begin
                  cooldown_cnt       <= CFG_COOLDOWN_CYC;
                  stop_retry_pending <= 1'b0;
                  state_o            <= FSM_IDLE;
                end else if (opp_bbo_valid_w && tx_can_issue) begin
                  order_rem_shares   <= cur_abs_pos_w;
                  active_token       <= next_token;
                  next_token         <= next_token + 32'd1;
                  stop_retry_pending <= 1'b0;
                  ouch_tx_o          <= retry_stop_cmd_w;
                end else begin
                  stop_retry_pending <= 1'b1;
                end
              end

              default: begin end
            endcase
          end else if (stop_retry_pending && opp_bbo_valid_w && tx_idle) begin
            order_rem_shares   <= cur_abs_pos_w;
            active_token       <= next_token;
            next_token         <= next_token + 32'd1;
            stop_retry_pending <= 1'b0;
            ouch_tx_o          <= retry_stop_cmd_w;
          end
        end

        FSM_HALTED: begin
          if (!trading_halted_i) begin
            state_o <= FSM_IDLE;
          end
        end

        default: begin
          state_o <= FSM_IDLE;
        end
      endcase
    end
  end

endmodule
