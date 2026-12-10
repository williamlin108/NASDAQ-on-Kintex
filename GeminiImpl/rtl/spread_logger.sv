`timescale 1ns / 1ps
/*
 * spread_logger: emits one log record each time the spread or our queue position changes.
 *
 * Watches best bid/ask from level_book and shares before/after from queue_position. When
 * (both_sides, spread, shares_before, shares_after) differs from the last record emitted,
 * it pulses rec_valid for one cycle with that record and the latest message timestamp.
 * The testbench writes the stream to a file for the spread distribution graph. After the
 * global fault is raised it emits nothing more (handoff "Fault handling", response 4).
 *
 * Pipeline: stage 1 registers the candidate record (the subtract), stage 2 compares it
 * with the last emitted record and registers the output. rec appears 2 cycles after the
 * inputs change.
 */

module spread_logger
  import tracker_pkg::*;
(
  input  logic        clk,
  input  logic        rst,
  input  logic        fault,
  input  logic [47:0] ts,
  input  logic        bid_valid,
  input  logic [31:0] bid_price,
  input  logic        ask_valid,
  input  logic [31:0] ask_price,
  input  logic [31:0] shares_before,
  input  logic [31:0] shares_after,
  output log_rec_t    rec,
  output logic        rec_valid
);

  log_rec_t cand;     // stage 1: the record the current inputs describe
  logic     changed;  // cand differs from the last emitted record in a logged field

  // Builds the candidate record from the inputs; spread is 0 unless both sides exist.
  always_ff @(posedge clk) begin
    if (rst) begin
      cand <= '0;
    end else begin
      cand.ts            <= ts;
      cand.both_sides    <= bid_valid && ask_valid;
      // Our choice: a crossed book (possible only before the trading window, where
      // level_book does not check) just wraps; the log reader sees a huge spread.
      cand.spread        <= (bid_valid && ask_valid) ? ask_price - bid_price : 32'd0;
      cand.shares_before <= shares_before;
      cand.shares_after  <= shares_after;
    end
  end

  // rec only changes when a record is emitted, so it doubles as the last emitted record;
  // ts is left out because a new timestamp alone is not a change worth logging.
  assign changed = (cand.both_sides    != rec.both_sides)
                || (cand.spread        != rec.spread)
                || (cand.shares_before != rec.shares_before)
                || (cand.shares_after  != rec.shares_after);

  // Emits the candidate for one cycle when it changed, unless a fault has stopped logging.
  always_ff @(posedge clk) begin
    if (rst) begin
      // Our choice: the reference starts all zero (no book, no position), so the empty
      // book after reset logs nothing and the first record is the first real change.
      rec       <= '0;
      rec_valid <= 1'b0;
    end else begin
      rec_valid <= 1'b0;
      if (changed && !fault) begin
        rec       <= cand;
        rec_valid <= 1'b1;
      end
    end
  end

endmodule
