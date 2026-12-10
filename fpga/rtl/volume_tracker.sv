`timescale 1ns / 1ps
/*
 * volume_tracker: traded shares per fixed time interval and the change from the last one.
 *
 * Snoops every accepted decoded ITCH message. acc counts this interval's traded shares,
 * last holds the previous interval's total and deriv = acc - last, captured when an
 * interval ends. Interval boundaries come from the ITCH timestamp (interval =
 * 2**INTERVAL_SHIFT ns), so a replay behaves the same at any speed. A quiet interval with
 * no messages is skipped, not counted as 0 (accepted by the handoff).
 *
 * Spec: handoff "Volume tracker" section; the always_ff below is its code block.
 */

module volume_tracker
  import tracker_pkg::*;
#(
  parameter int INTERVAL_SHIFT = 20,   // interval = 2**INTERVAL_SHIFT ns (20: about 1.05 ms)
  parameter bit COUNT_Q        = 1'b0  // count Q (cross/auction) shares as volume
) (
  input  logic               clk,
  input  logic               rst,
  // Only mtype, ts, shares and printable are used; the rest of the shared struct is not.
  /* verilator lint_off UNUSEDSIGNAL */
  input  itch_msg_t          msg,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic               msg_fire,
  output logic        [31:0] acc,
  output logic        [31:0] last,
  output logic signed [32:0] deriv
);

  logic        trade_valid;   // this message adds to the accumulator
  logic [31:0] trade_shares;  // shares it adds
  logic [47:0] idx_prev;      // interval index of the previous message
  logic        tick;          // this message starts a new interval

  // Picks out the traded shares of one message: E, printable C, P, and Q when COUNT_Q.
  always_comb begin
    trade_shares = msg.shares;
    unique case (msg.mtype)
      "E":     trade_valid = 1'b1;
      "C":     trade_valid = msg.printable;
      "P":     trade_valid = 1'b1;
      "Q":     trade_valid = COUNT_Q;
      // B (broken trade) and every non-trade message leave the accumulator alone.
      default: trade_valid = 1'b0;
    endcase
  end

  assign tick = msg_fire && ((msg.ts >> INTERVAL_SHIFT) != idx_prev);

  // Closes the interval on a tick (deriv, last, restart acc), else accumulates trades.
  always_ff @(posedge clk) begin
    if (rst) begin
      acc <= '0; last <= '0; deriv <= '0; idx_prev <= '0;
    end else if (tick) begin
      deriv    <= $signed({1'b0, acc}) - $signed({1'b0, last});
      last     <= acc;
      // The message that opens the interval belongs to it, so its trade starts acc.
      acc      <= trade_valid ? trade_shares : '0;
      idx_prev <= msg.ts >> INTERVAL_SHIFT;
    end else if (msg_fire && trade_valid) begin
      acc <= acc + trade_shares;
    end
  end

endmodule
