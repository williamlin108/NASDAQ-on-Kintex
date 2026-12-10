`timescale 1ns / 1ps
/*
 * decision: the handoff's 6-state, long-only trading state machine plus the trading window.
 *
 * Buys ORDER_SHARES at the best bid when that queue should fill soon
 * (bid shares < FILL_K * last) and volume is not dropping sharply (deriv >= -DERIV_DROP, a
 * deliberate addition to avoid a livelock; see S_IDLE), then sells everything held at the best ask. Cancel rules
 * (checked only after queue_position has claimed our order) pull a resting buy whose queue
 * grew too long, whose volume dropped sharply or whose price was left behind by the market,
 * and a resting sell whose price was left behind (the sell's queue-too-long rule is dropped
 * on purpose to avoid a livelock; see sell_rule). Fills come only from OUCH Executed events for the current order
 * token and are counted in every state. A trading-window pause, trade_enable going low or
 * the global fault cancels the working order; LONG then holds its shares until trading is
 * enabled again (a fault never clears before reset). There is no stop-loss.
 *
 * Trading window: opens on the first Q with cross type 'O'; closes for good on a message
 * with ts >= CLOSE_GUARD_TS or an S with event code 'M' or 'E'; an H with a trading state
 * other than 'T' pauses it until a Q with cross type 'H'.
 *
 * Spec: handoff sections "Decision module", "Fault handling", "Trading window";
 * ports: docs/interfaces.md.
 */
module decision
  import tracker_pkg::*;
#(
  parameter logic [31:0] ORDER_SHARES   = 100,
  parameter logic [31:0] FILL_K         = 4,
  parameter logic [32:0] DERIV_DROP     = 1000,
  parameter logic [47:0] CLOSE_GUARD_TS = 48'd57000000000000
) (
  input  logic                 clk,
  input  logic                 rst,
  input  itch_msg_t            msg,
  input  logic                 msg_fire,
  input  logic                 trade_enable,
  input  logic                 fault,
  input  logic                 bid_valid,
  input  logic [31:0]          bid_price,
  input  logic [IDX_W-1:0]     bid_idx,
  input  logic [LEVEL_W-1:0]   bid_shares,
  input  logic                 ask_valid,
  input  logic [31:0]          ask_price,
  input  logic [IDX_W-1:0]     ask_idx,
  input  logic                 claimed,
  input  logic [31:0]          shares_before,
  input  logic [31:0]          last,
  input  logic signed [32:0]   deriv,
  input  ouch_evt_t            evt,
  input  logic                 evt_valid,
  output order_req_t           req,
  output logic                 req_valid,
  output logic                 send_valid,
  output logic                 send_side,
  output logic [IDX_W-1:0]     send_idx,
  output logic [31:0]          send_shares,
  output logic                 trade_window,
  output logic [2:0]           state,
  output logic [31:0]          position
);

  // State encoding (exported on `state` for the ILA).
  localparam logic [2:0] S_IDLE         = 3'd0;
  localparam logic [2:0] S_BUY_WORKING  = 3'd1;
  localparam logic [2:0] S_CANCEL_BUY   = 3'd2;
  localparam logic [2:0] S_LONG         = 3'd3;
  localparam logic [2:0] S_SELL_WORKING = 3'd4;
  localparam logic [2:0] S_CANCEL_SELL  = 3'd5;

  // deriv is compared against -DERIV_DROP; DERIV_DROP must stay below 2^32.
  localparam logic signed [32:0] NEG_DROP = -$signed(DERIV_DROP);

  // ---------------------------------------------------------------------------
  // Registers
  // ---------------------------------------------------------------------------
  logic [63:0] fill_limit;    // FILL_K * last, registered (DSP multiply)
  logic        win_open;      // first Q 'O' seen
  logic        win_closed;    // close guard / end of market seen (sticky)
  logic        win_paused;    // inside a halt, waiting for Q 'H'

  logic [31:0] token;         // token of the current (latest) order; 0 = none yet
  logic        ord_side;      // 1 = current order is a buy
  logic [31:0] ord_shares;    // shares the current order was entered for
  logic [31:0] ord_price;     // price the current order was entered at
  logic [31:0] filled;        // shares of the current order executed so far

  // ---------------------------------------------------------------------------
  // Next-state decode (combinational)
  // ---------------------------------------------------------------------------
  logic        enabled;
  logic        is_exec;
  logic        is_canceled;
  logic        fully_filled;
  logic        queue_too_long;
  logic        deriv_dropped;   // volume fell faster than DERIV_DROP this interval
  logic        buy_rule;
  logic        sell_rule;
  logic [2:0]  next_state;
  logic        do_enter;      // send a new order this cycle
  logic        do_cancel;     // send a cancel for the current order this cycle
  logic        enter_side;
  logic [31:0] enter_shares;
  logic [31:0] enter_price;
  logic [IDX_W-1:0] enter_idx;

  // Fields of the snooped message / OUCH event this module has no use for.
  logic unused_ok;
  assign unused_ok = ^{msg.ref_num, msg.new_ref, msg.side, msg.price, msg.shares,
                       msg.printable, evt.order_ref, evt.price};

  assign enabled      = trade_enable && trade_window && !fault;
  assign is_exec      = evt_valid && evt.kind == OUCH_EXECUTED && evt.token == token;
  assign is_canceled  = evt_valid && evt.kind == OUCH_CANCELED && evt.token == token;
  assign fully_filled = filled == ord_shares;

  // Cancel rules apply only after the claim, because shares_before is not valid before it.
  // The price checks also require the side to exist (our choice: the doc is silent on an
  // empty side, and a missing level says nothing about the market moving away from us).
  assign queue_too_long = {32'd0, shares_before} > fill_limit;
  assign deriv_dropped  = deriv < NEG_DROP;
  assign buy_rule  = claimed && (queue_too_long || deriv_dropped ||
                                 (bid_valid && bid_price > ord_price));
  // Deliberate deviation from the handoff table (coordinator decision, board #50): the sell
  // does NOT cancel on before > FILL_K * last. LONG re-posts at the best ask with no queue
  // check, so a re-post at the same price joins the back of the same queue and the
  // sell -> claim -> cancel -> re-sell loop livelocks (seen on the real QQQ replay). Only a
  // drop of the best ask below our price cancels, so the position always exits.
  assign sell_rule = claimed && ask_valid && ask_price < ord_price;

  assign trade_window = win_open && !win_closed && !win_paused;

  // Registers FILL_K * last so the multiply has its own pipeline stage.
  always_ff @(posedge clk) begin
    if (rst) fill_limit <= '0;
    else     fill_limit <= 64'(FILL_K) * 64'(last);
  end

  // Tracks the trading window from the snooped Q, H and S messages and every timestamp.
  always_ff @(posedge clk) begin
    if (rst) begin
      win_open   <= 1'b0;
      win_closed <= 1'b0;
      win_paused <= 1'b0;
    end else if (msg_fire) begin
      if (msg.ts >= CLOSE_GUARD_TS ||
          (msg.mtype == "S" && (msg.code == "M" || msg.code == "E")))
        win_closed <= 1'b1;
      if (msg.mtype == "Q" && msg.code == "O")
        win_open <= 1'b1;
      // Halt pause/resume: only an H other than 'T' pauses, only the halt cross resumes.
      if (msg.mtype == "H" && msg.code != "T")
        win_paused <= 1'b1;
      else if (msg.mtype == "Q" && msg.code == "H")
        win_paused <= 1'b0;
    end
  end

  // Decides the next state and whether to enter an order or cancel the current one.
  always_comb begin
    next_state   = state;
    do_enter     = 1'b0;
    do_cancel    = 1'b0;
    enter_side   = 1'b1;
    enter_shares = ORDER_SHARES;
    enter_price  = bid_price;
    enter_idx    = bid_idx;
    case (state)
      S_IDLE: begin
        // last == 0 gives fill_limit == 0, which no queue is below: no volume, no trade.
        // Deliberate deviation from the handoff table (coordinator decision, board #53/#54):
        // never enter while deriv < -DERIV_DROP. The buy cancel rule would kill that buy as
        // soon as it is claimed, and IDLE would re-enter at once, giving a buy/cancel
        // livelock for a whole interval (seen on the real QQQ replay).
        if (enabled && bid_valid && {40'd0, bid_shares} < fill_limit && !deriv_dropped) begin
          do_enter   = 1'b1;
          next_state = S_BUY_WORKING;
        end
      end
      S_BUY_WORKING: begin
        if (fully_filled) begin
          next_state = S_LONG;
        end else if (!enabled || buy_rule) begin
          do_cancel  = 1'b1;
          next_state = S_CANCEL_BUY;
        end
      end
      S_LONG: begin
        if (enabled && ask_valid) begin
          do_enter     = 1'b1;
          enter_side   = 1'b0;
          enter_shares = position;
          enter_price  = ask_price;
          enter_idx    = ask_idx;
          next_state   = S_SELL_WORKING;
        end
      end
      S_SELL_WORKING: begin
        if (fully_filled) begin
          next_state = S_IDLE;
        end else if (!enabled || sell_rule) begin
          do_cancel  = 1'b1;
          next_state = S_CANCEL_SELL;
        end
      end
      S_CANCEL_BUY, S_CANCEL_SELL: begin
        // A full fill can beat the cancel; the exchange then sends no Canceled.
        if (is_canceled || fully_filled)
          next_state = (position == '0) ? S_IDLE : S_LONG;
      end
      default: next_state = S_IDLE;  // unreachable encodings recover to IDLE
    endcase
  end

  // Advances the state and records the current order's token, side, size and price.
  always_ff @(posedge clk) begin
    if (rst) begin
      state      <= S_IDLE;
      token      <= '0;
      ord_side   <= 1'b0;
      ord_shares <= '0;
      ord_price  <= '0;
    end else begin
      state <= next_state;
      if (do_enter) begin
        token      <= token + 32'd1;
        ord_side   <= enter_side;
        ord_shares <= enter_shares;
        ord_price  <= enter_price;
      end
    end
  end

  // Drives the one-cycle OUCH request and the matching send pulse to queue_position.
  always_ff @(posedge clk) begin
    if (rst) begin
      req         <= '0;
      req_valid   <= 1'b0;
      send_valid  <= 1'b0;
      send_side   <= 1'b0;
      send_idx    <= '0;
      send_shares <= '0;
    end else begin
      req_valid  <= do_enter || do_cancel;
      send_valid <= do_enter;
      if (do_enter) begin
        req         <= '{is_cancel: 1'b0, token: token + 32'd1, side: enter_side,
                         shares: enter_shares, price: enter_price};
        send_side   <= enter_side;
        send_idx    <= enter_idx;
        send_shares <= enter_shares;
      end else if (do_cancel) begin
        // A cancel needs only the token; the other fields repeat the order for the log.
        req <= '{is_cancel: 1'b1, token: token, side: ord_side,
                 shares: ord_shares, price: ord_price};
      end
    end
  end

  // Counts OUCH executions of the current order into `filled` and the position, in any state.
  always_ff @(posedge clk) begin
    if (rst) begin
      filled   <= '0;
      position <= '0;
    end else begin
      if (do_enter)
        filled <= '0;
      else if (is_exec)
        filled <= filled + evt.shares;
      if (is_exec)
        position <= ord_side ? position + evt.shares : position - evt.shares;
    end
  end

endmodule
