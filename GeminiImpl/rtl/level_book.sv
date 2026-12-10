`timescale 1ns / 1ps
/*
 * level_book: the price-level book of the tracked stock (handoff "Level table and window").
 *
 * Two copies of the shares resting at each price get every in-table delta:
 *   - the level table, block RAM, 2 sides x TABLE_TICKS x LEVEL_W, the true count at every
 *     price, updated by a read-modify-write that forwards the value it just wrote;
 *   - the level window, 2 sides x WINDOW_TICKS registers starting at window_base, a copy of
 *     the table near the touch. It gives best bid/ask (registered priority encoders) and
 *     the combinational q_shares lookup used by queue_position.
 * When the touch nears a window edge the window recentres: raise hold, wait for the delta
 * stream to go quiet, shift the registers in one cycle, refill the new edge levels from the
 * table, drop hold. Sanity checks: no negative level (always), and inside the trading
 * window an uncrossed book with both window sides non-empty.
 *
 * Timing contract (docs/interfaces.md): the window absorbs a delta at the clock edge that
 * ends its d_valid cycle, so q_shares shows the pre-delta level during that cycle.
 * Deltas with in_table = 0 are ignored (handoff: prices outside the table).
 */

module level_book
  import tracker_pkg::*;
#(
  parameter logic [31:0] OPEN_PRICE = 32'd2_000_000,  // price of table index 0
  parameter int          EDGE_TICKS = 4               // recentre when the touch is this close
) (
  input  logic               clk,
  input  logic               rst,
  input  delta_t             d,
  input  logic               d_valid,
  input  logic               pipe_empty,
  output logic               hold,
  input  logic               trade_window,
  output logic               bid_valid,
  output logic        [31:0] bid_price,
  output logic [IDX_W-1:0]   bid_idx,
  output logic [LEVEL_W-1:0] bid_shares,
  output logic               ask_valid,
  output logic        [31:0] ask_price,
  output logic [IDX_W-1:0]   ask_idx,
  output logic [LEVEL_W-1:0] ask_shares,
  input  logic               q_side,
  input  logic [IDX_W-1:0]   q_idx,
  output logic [LEVEL_W-1:0] q_shares,
  output logic               q_hit,
  output logic               fault_req,
  output fault_code_e        fault_code
);

  localparam int W = WINDOW_TICKS;
  localparam logic [IDX_W:0]   HALF_W    = (IDX_W + 1)'(W >> 1);
  localparam logic [IDX_W:0]   BASE_MAX  = (IDX_W + 1)'(TABLE_TICKS - W);
  // Our choice: the window starts mid-table; the empty-window recentre moves it to the
  // first orders anyway.
  localparam logic [IDX_W-1:0] BASE_INIT = IDX_W'((TABLE_TICKS - W) >> 1);
  localparam logic [IDX_W:0]   EDGE_LO   = (IDX_W + 1)'(EDGE_TICKS);
  localparam logic [IDX_W:0]   EDGE_HI   = (IDX_W + 1)'(W - EDGE_TICKS);
  // Cycles from a window change until it reaches the fault compares (window -> bitmap ->
  // encoder -> outputs -> compare = 4), plus margin. Our choice.
  localparam logic [2:0]       SETTLE    = 3'd6;
  localparam logic [2:0]       COOL      = 3'd6;   // same depth, for the shift decision

  typedef enum logic [2:0] {
    S_CLEAR,  // sweeping zeros into the table after rst
    S_IDLE,   // normal operation, hold low
    S_WAIT,   // hold high, waiting for the delta stream and the RMW pipeline to drain
    S_SHIFT,  // one cycle: shift the window registers and move window_base
    S_FILL,   // reading the new edge levels from the table, one per cycle
    S_DRAIN   // last table read lands in the window
  } state_e;

  state_e state;

  // ---------------------------------------------------------------------------
  // Unused delta fields
  // ---------------------------------------------------------------------------
  logic unused_delta_bits;
  assign unused_delta_bits = ^{d.mtype, d.ts, d.ref_num, d.price, d.gen, d.gone};

  // ---------------------------------------------------------------------------
  // Delta decode
  // ---------------------------------------------------------------------------
  logic [IDX_W-1:0] window_base;
  logic             d_tbl;      // an in-table delta this cycle (ignored while clearing)
  logic [IDX_W:0]   d_off;      // idx - window_base, wraps to bit IDX_W set below the base
  logic             d_in_win;
  logic [WIDX_W-1:0] d_widx;

  assign d_tbl    = d_valid && d.in_table && (state != S_CLEAR);
  assign d_off    = {1'b0, d.idx} - {1'b0, window_base};
  assign d_in_win = (d_off[IDX_W:WIDX_W] == '0);
  assign d_widx   = d_off[WIDX_W-1:0];

  // ---------------------------------------------------------------------------
  // Level table: block RAM, one read port and one write port, read-modify-write
  // ---------------------------------------------------------------------------
  (* ram_style = "block" *) logic [LEVEL_W-1:0] tbl [2*TABLE_TICKS];

  logic [IDX_W:0]   tbl_raddr, tbl_waddr;
  logic             tbl_we;
  logic [LEVEL_W-1:0] tbl_wdata, tbl_rdata;

  // Synchronous read and write; a same-address collision reads stale data, which the RMW
  // stage replaces with the forwarded value.
  always_ff @(posedge clk) begin
    if (tbl_we) tbl[tbl_waddr] <= tbl_wdata;
    tbl_rdata <= tbl[tbl_raddr];
  end

  // RMW stage 1: the cycle after a delta, the read data is back and the sum is written.
  logic               s1_valid, s1_add;
  logic [IDX_W:0]     s1_addr;
  logic [31:0]        s1_shares;
  logic               wl_valid;   // a table write happened at the last edge
  logic [IDX_W:0]     wl_addr;
  logic [LEVEL_W-1:0] wl_data;
  logic [LEVEL_W-1:0] rmw_old, rmw_new;
  logic               rmw_neg;

  // Captures each in-table delta for the table RMW, and the write just made for forwarding.
  always_ff @(posedge clk) begin
    if (rst) begin
      s1_valid <= 1'b0; s1_add <= 1'b0; s1_addr <= '0; s1_shares <= '0;
      wl_valid <= 1'b0; wl_addr <= '0; wl_data <= '0;
    end else begin
      s1_valid  <= d_tbl;
      s1_add    <= d.add;
      s1_addr   <= {d.side, d.idx};
      s1_shares <= d.shares;
      wl_valid  <= s1_valid;
      wl_addr   <= s1_addr;
      wl_data   <= rmw_new;
    end
  end

  // Old level (forwarded when the previous delta wrote the same address) and the new one.
  always_comb begin
    rmw_old = (wl_valid && wl_addr == s1_addr) ? wl_data : tbl_rdata;
    // Shares wider than LEVEL_W wrap; the handoff fixes the level at 24 bits.
    rmw_new = s1_add ? rmw_old + s1_shares[LEVEL_W-1:0] : rmw_old - s1_shares[LEVEL_W-1:0];
    rmw_neg = s1_valid && !s1_add && (s1_shares > 32'(rmw_old));
  end

  // Clear sweep after rst; also the address mux for the shared write port.
  logic [IDX_W:0] clr_addr;

  always_ff @(posedge clk) begin
    if (rst) clr_addr <= '0;
    else if (state == S_CLEAR) clr_addr <= clr_addr + 1'b1;
  end

  // Fill read request (driven by the shift FSM below).
  logic [IDX_W:0] fill_raddr;

  // Write port: zeros while clearing, else the RMW result; read port: refill or new delta.
  always_comb begin
    tbl_we    = (state == S_CLEAR) || s1_valid;
    tbl_waddr = (state == S_CLEAR) ? clr_addr : s1_addr;
    tbl_wdata = (state == S_CLEAR) ? '0 : rmw_new;
    tbl_raddr = (state == S_FILL) ? fill_raddr : {d.side, d.idx};
  end

  // ---------------------------------------------------------------------------
  // Level window registers
  // ---------------------------------------------------------------------------
  logic [W-1:0][LEVEL_W-1:0] win [2];

  logic [LEVEL_W-1:0] win_old, win_new;
  logic               win_neg;

  // Window level a delta hits, its new value, and whether it would go negative.
  always_comb begin
    win_old = win[d.side][d_widx];
    win_new = d.add ? win_old + d.shares[LEVEL_W-1:0] : win_old - d.shares[LEVEL_W-1:0];
    win_neg = d_tbl && d_in_win && !d.add && (d.shares > 32'(win_old));
  end

  // Shift parameters, computed in S_SHIFT from the chosen new base.
  logic [IDX_W-1:0] new_base;
  logic [IDX_W:0]   shift_k;     // new_base - window_base, two's complement
  logic             shift_up;    // window moves to higher prices
  logic [IDX_W:0]   shift_abs;
  logic [WIDX_W:0]  fill_n;      // min(|k|, W): new levels per side
  logic [10:0]      shift_bits;  // fill_n * LEVEL_W (24 = 16 + 8)

  always_comb begin
    shift_k    = {1'b0, new_base} - {1'b0, window_base};
    shift_up   = !shift_k[IDX_W];
    shift_abs  = shift_up ? shift_k : -shift_k;
    fill_n     = (shift_abs >= (IDX_W + 1)'(W)) ? (WIDX_W + 1)'(W) : shift_abs[WIDX_W:0];
    shift_bits = {fill_n, 4'b0} + {1'b0, fill_n, 3'b0};
  end

  // Table read data pipeline for the refill.
  logic               fr_valid, fr_side;
  logic [WIDX_W-1:0]  fr_widx;

  // Window update: zero on rst, one-cycle shift, refill from the table, or a delta.
  always_ff @(posedge clk) begin
    if (rst) begin
      win[0] <= '0;
      win[1] <= '0;
    end else if (state == S_SHIFT) begin
      // Up: new widx i holds old widx i+k; vacated levels zero-fill until refilled.
      win[0] <= shift_up ? (win[0] >> shift_bits) : (win[0] << shift_bits);
      win[1] <= shift_up ? (win[1] >> shift_bits) : (win[1] << shift_bits);
    end else if (fr_valid) begin
      win[fr_side][fr_widx] <= tbl_rdata;
    end else if (d_tbl && d_in_win) begin
      win[d.side][d_widx] <= win_new;
    end
  end

  // Combinational lookup for queue_position: shows the level before this cycle's delta.
  logic [IDX_W:0] q_off;
  assign q_off    = {1'b0, q_idx} - {1'b0, window_base};
  assign q_hit    = (q_off[IDX_W:WIDX_W] == '0);
  assign q_shares = q_hit ? win[q_side][q_off[WIDX_W-1:0]] : '0;

  // ---------------------------------------------------------------------------
  // Best bid / ask: bitmap -> priority encoder -> outputs, one register per step
  // ---------------------------------------------------------------------------
  // The window is a true copy of the table except while it is being refilled.
  logic window_ok;
  assign window_ok = (state != S_FILL) && (state != S_DRAIN);

  // Highest set bit of v (best bid: highest non-zero buy level), with a found flag.
  function automatic logic [WIDX_W:0] highest_set(input logic [W-1:0] v);
    highest_set = '0;
    for (int i = 0; i < W; i++) if (v[i]) highest_set = {1'b1, WIDX_W'(i)};
  endfunction

  // Lowest set bit of v (best ask: lowest non-zero sell level), with a found flag.
  function automatic logic [WIDX_W:0] lowest_set(input logic [W-1:0] v);
    lowest_set = '0;
    for (int i = W - 1; i >= 0; i--) if (v[i]) lowest_set = {1'b1, WIDX_W'(i)};
  endfunction

  logic [W-1:0]       nz_a [2];   // stage A: non-zero levels per side
  logic [IDX_W-1:0]   base_a, base_b;
  logic               ok_a, ok_b;
  logic [WIDX_W:0]    enc_bid, enc_ask;
  logic [WIDX_W:0]    bid_b, ask_b;   // stage B: {found, widx}
  logic [LEVEL_W-1:0] bid_sh_b, ask_sh_b;
  logic [IDX_W-1:0]   bid_idx_n, ask_idx_n;

  assign enc_bid   = highest_set(nz_a[1]);
  assign enc_ask   = lowest_set(nz_a[0]);
  assign bid_idx_n = base_b + IDX_W'(bid_b[WIDX_W-1:0]);
  assign ask_idx_n = base_b + IDX_W'(ask_b[WIDX_W-1:0]);

  // Stage A and B: register the non-zero bitmaps, then the encoder results and shares.
  always_ff @(posedge clk) begin
    if (rst) begin
      nz_a[0] <= '0; nz_a[1] <= '0; base_a <= '0; ok_a <= 1'b0;
      bid_b <= '0; ask_b <= '0; bid_sh_b <= '0; ask_sh_b <= '0; base_b <= '0; ok_b <= 1'b0;
    end else begin
      for (int i = 0; i < W; i++) begin
        nz_a[0][i] <= |win[0][i];
        nz_a[1][i] <= |win[1][i];
      end
      base_a   <= window_base;
      ok_a     <= window_ok;
      bid_b    <= enc_bid;
      ask_b    <= enc_ask;
      bid_sh_b <= win[1][enc_bid[WIDX_W-1:0]];
      ask_sh_b <= win[0][enc_ask[WIDX_W-1:0]];
      base_b   <= base_a;
      // The shares are read a cycle after the bitmap; both must be from a settled window.
      ok_b     <= ok_a && window_ok && (window_base == base_a);
    end
  end

  // Stage C: the registered outputs, frozen while the window is mid-shift.
  always_ff @(posedge clk) begin
    if (rst) begin
      bid_valid <= 1'b0; bid_idx <= '0; bid_price <= '0; bid_shares <= '0;
      ask_valid <= 1'b0; ask_idx <= '0; ask_price <= '0; ask_shares <= '0;
    end else if (ok_b) begin
      bid_valid  <= bid_b[WIDX_W];
      bid_idx    <= bid_idx_n;
      bid_price  <= idx_to_price(bid_idx_n, OPEN_PRICE);
      bid_shares <= bid_sh_b;
      ask_valid  <= ask_b[WIDX_W];
      ask_idx    <= ask_idx_n;
      ask_price  <= idx_to_price(ask_idx_n, OPEN_PRICE);
      ask_shares <= ask_sh_b;
    end
  end

  // ---------------------------------------------------------------------------
  // Window shift decision
  // ---------------------------------------------------------------------------
  logic             out_pend;   // an in-table add landed outside the window
  logic [IDX_W-1:0] out_idx;    // the latest such add
  logic [IDX_W:0]   bid_off, ask_off, centre, target, target_lo;
  logic             near_edge, empty_add;
  logic [IDX_W-1:0] want_base_c;
  logic             want_r;
  logic [IDX_W-1:0] want_base_r;
  logic [2:0]       cool;

  // Picks the recentre target: mid of bid/ask (or the side that exists), or the latest
  // outside add when the whole window is empty; new base = target - W/2, clamped.
  always_comb begin
    bid_off   = {1'b0, bid_idx} - {1'b0, window_base};
    ask_off   = {1'b0, ask_idx} - {1'b0, window_base};
    // Two-sided: the bid nearing the low edge or the ask nearing the high edge. One-sided
    // (coordinator's rule, so a pre-market book drags the window along): either edge.
    if (bid_valid && ask_valid)
      near_edge = (bid_off < EDGE_LO) || (ask_off >= EDGE_HI);
    else if (bid_valid)
      near_edge = (bid_off < EDGE_LO) || (bid_off >= EDGE_HI);
    else if (ask_valid)
      near_edge = (ask_off < EDGE_LO) || (ask_off >= EDGE_HI);
    else
      near_edge = 1'b0;
    empty_add = !bid_valid && !ask_valid && out_pend;
    if (bid_valid && ask_valid) centre = ({1'b0, bid_idx} + {1'b0, ask_idx}) >> 1;
    else if (bid_valid)         centre = {1'b0, bid_idx};
    else                        centre = {1'b0, ask_idx};
    target    = empty_add ? {1'b0, out_idx} : centre;
    target_lo = target - HALF_W;
    if (target < HALF_W)          want_base_c = '0;
    else if (target_lo > BASE_MAX) want_base_c = BASE_MAX[IDX_W-1:0];
    else                          want_base_c = target_lo[IDX_W-1:0];
  end

  // Registers the decision (it feeds the FSM), and tracks the latest outside add.
  always_ff @(posedge clk) begin
    if (rst) begin
      want_r <= 1'b0; want_base_r <= '0; out_pend <= 1'b0; out_idx <= '0;
    end else begin
      want_r      <= (near_edge || empty_add) && (want_base_c != window_base);
      want_base_r <= want_base_c;
      // Our choice: the pending outside add is kept until the next shift (latest wins),
      // so a window that empties later still recentres on it.
      if (state == S_SHIFT) out_pend <= 1'b0;
      else if (d_tbl && d.add && !d_in_win) begin
        out_pend <= 1'b1;
        out_idx  <= d.idx;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Shift FSM (also owns the clear sweep and hold)
  // ---------------------------------------------------------------------------
  logic [WIDX_W+1:0] fill_cnt;   // {level number, side}
  logic [WIDX_W-1:0] fill_w0;    // first new widx
  logic [WIDX_W:0]   fill_n_r;   // fill_n captured at the shift (k is 0 afterwards)
  logic [WIDX_W+1:0] fill_last;
  logic [WIDX_W-1:0] fill_widx;
  state_e            state_n;

  assign fill_widx  = fill_w0 + fill_cnt[WIDX_W:1];
  assign fill_raddr = {fill_cnt[0], window_base + IDX_W'(fill_widx)};
  assign fill_last  = {fill_n_r - 1'b1, 1'b1};

  // Next state: clear, idle, wait for a quiet stream, shift, refill, drain.
  always_comb begin
    state_n = state;
    unique case (state)
      S_CLEAR: if (clr_addr == '1) state_n = S_IDLE;
      S_IDLE:  if (want_r && cool == '0) state_n = S_WAIT;
      S_WAIT:  if (pipe_empty && !d_valid && !s1_valid) state_n = S_SHIFT;
      S_SHIFT: state_n = S_FILL;
      S_FILL:  if (fill_cnt == fill_last) state_n = S_DRAIN;
      S_DRAIN: state_n = S_IDLE;
      default: state_n = S_IDLE;
    endcase
  end

  // State, hold (a register, per the stall rule), base and the refill counters.
  always_ff @(posedge clk) begin
    if (rst) begin
      state <= S_CLEAR; hold <= 1'b1; window_base <= BASE_INIT; new_base <= '0;
      fill_cnt <= '0; fill_w0 <= '0; fill_n_r <= '0; cool <= '0;
      fr_valid <= 1'b0; fr_side <= 1'b0; fr_widx <= '0;
    end else begin
      state <= state_n;
      hold  <= (state_n != S_IDLE);
      if (state == S_IDLE && state_n == S_WAIT) new_base <= want_base_r;
      if (state == S_SHIFT) begin
        window_base <= new_base;
        fill_cnt    <= '0;
        fill_n_r    <= fill_n;
        // Up: the new levels are the top fill_n widx; down: the bottom fill_n.
        fill_w0     <= shift_up ? WIDX_W'((WIDX_W + 1)'(W) - fill_n) : '0;
      end else if (state == S_FILL) begin
        fill_cnt <= fill_cnt + 1'b1;
      end
      fr_valid <= (state == S_FILL);
      fr_side  <= fill_cnt[0];
      fr_widx  <= fill_widx;
      if (state == S_DRAIN) cool <= COOL;
      else if (cool != '0)  cool <= cool - 1'b1;
    end
  end

  // ---------------------------------------------------------------------------
  // Sanity checks
  // ---------------------------------------------------------------------------
  logic [2:0] settle;
  logic       settled;    // a whole message boundary, outputs caught up, not mid-shift
  logic       crossed_r, empty_r;
  logic       neg_now, book_bad;

  // Counts down after the last window change so the checks see caught-up outputs.
  always_ff @(posedge clk) begin
    if (rst) settle <= SETTLE;
    else if (d_tbl || state != S_IDLE) settle <= SETTLE;
    else if (settle != '0) settle <= settle - 1'b1;
  end

  // Our choice: pipe_empty marks a message boundary, so the two halves of a U (which may
  // empty a side for a cycle) are never checked in between.
  assign settled  = (settle == '0) && pipe_empty && !d_valid && (state == S_IDLE);
  assign neg_now  = win_neg || rmw_neg;
  assign book_bad = trade_window && settled && (crossed_r || empty_r);

  // Registers the book compares, then raises the fault (negative wins over the others).
  always_ff @(posedge clk) begin
    if (rst) begin
      crossed_r <= 1'b0; empty_r <= 1'b0; fault_req <= 1'b0; fault_code <= FC_NONE;
    end else begin
      crossed_r <= bid_valid && ask_valid && (bid_price >= ask_price);
      empty_r   <= !bid_valid || !ask_valid;
      fault_req <= neg_now || book_bad;
      if (neg_now)        fault_code <= FC_NEGATIVE;
      else if (book_bad)  fault_code <= crossed_r ? FC_CROSSED : FC_EMPTY_SIDE;
      else                fault_code <= FC_NONE;
    end
  end

endmodule
