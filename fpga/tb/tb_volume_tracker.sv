`timescale 1ns / 1ps
/*
 * tb_volume_tracker: self-checking testbench for volume_tracker.
 *
 * Runs one message sequence into two instances, COUNT_Q = 0 and COUNT_Q = 1, with
 * INTERVAL_SHIFT = 4 (16 ns intervals) so timestamps stay small. Covers E, printable and
 * non-printable C, P, Q, B and non-trade messages, a trade on the message that opens an
 * interval, skipped quiet intervals, negative deriv, a full-width deriv in both
 * directions and msg_fire = 0. Expected values are worked out by hand per step.
 */

module tb_volume_tracker;
  import tracker_pkg::*;

  localparam int SHIFT = 4;

  logic               clk;
  logic               rst = 1'b1;
  itch_msg_t          msg = '0;
  logic               msg_fire = 1'b0;
  logic        [31:0] acc0, last0, acc1, last1;
  logic signed [32:0] deriv0, deriv1;

  int checks = 0;
  int fails  = 0;

  volume_tracker #(.INTERVAL_SHIFT(SHIFT), .COUNT_Q(1'b0)) dut_q0 (
    .clk, .rst, .msg, .msg_fire, .acc(acc0), .last(last0), .deriv(deriv0));

  volume_tracker #(.INTERVAL_SHIFT(SHIFT), .COUNT_Q(1'b1)) dut_q1 (
    .clk, .rst, .msg, .msg_fire, .acc(acc1), .last(last1), .deriv(deriv1));

  // Free-running 10 ns clock.
  always begin
    clk = 1'b0; #5;
    clk = 1'b1; #5;
  end

  // Ends the run if the sequence hangs.
  initial begin
    #100000;
    $display("FAIL tb_volume_tracker: timeout");
    $fatal(1);
  end

  // Compares one value with its expectation and counts the result.
  task automatic check(input string what, input longint got, input longint exp);
    checks++;
    if (got != exp) begin
      fails++;
      $display("  MISMATCH %s: got %0d expected %0d", what, got, exp);
    end
  endtask

  // Drives one message for one cycle (from a negedge) and lets it be absorbed.
  task automatic send(input byte mtype, input logic [47:0] ts, input logic [31:0] shares,
                      input bit printable = 1'b0, input bit fire = 1'b1);
    @(negedge clk);
    msg           = '0;
    msg.mtype     = mtype;
    msg.ts        = ts;
    msg.shares    = shares;
    msg.price     = 32'd1000000;
    msg.printable = printable;
    msg_fire      = fire;
    @(negedge clk);
    msg_fire      = 1'b0;
  endtask

  // Checks acc, last and deriv of both instances after a step.
  task automatic expect_both(input string step,
                             input longint a0, input longint l0, input longint d0,
                             input longint a1, input longint l1, input longint d1);
    check({step, " acc  Q0"}, longint'(acc0), a0);
    check({step, " last Q0"}, longint'(last0), l0);
    check({step, " deriv Q0"}, longint'(deriv0), d0);
    check({step, " acc  Q1"}, longint'(acc1), a1);
    check({step, " last Q1"}, longint'(last1), l1);
    check({step, " deriv Q1"}, longint'(deriv1), d1);
  endtask

  // Checks a step where both instances must agree.
  task automatic expect_same(input string step, input longint a, input longint l,
                             input longint d);
    expect_both(step, a, l, d, a, l, d);
  endtask

  // Interval 0: every message type inside one interval.
  task automatic run_interval0();
    send("E", 1, 100);             expect_same("E", 100, 0, 0);
    send("C", 2, 50, 1'b1);        expect_same("C printable", 150, 0, 0);
    send("C", 3, 70, 1'b0);        expect_same("C non-printable", 150, 0, 0);
    send("P", 4, 25);              expect_same("P", 175, 0, 0);
    send("Q", 5, 1000);            expect_both("Q", 175, 0, 0, 1175, 0, 0);
    send("B", 6, 999);             expect_both("B", 175, 0, 0, 1175, 0, 0);
    send("A", 7, 500);             expect_both("A", 175, 0, 0, 1175, 0, 0);
  endtask

  // Rollovers: trade on the boundary message, non-trade boundary, skipped intervals.
  task automatic run_rollovers();
    // Interval 1 opens with an E: its shares start the new acc.
    send("E", 16, 10);             expect_both("boundary E", 10, 175, 175, 10, 1175, 1175);
    send("X", 20, 30);             expect_both("X", 10, 175, 175, 10, 1175, 1175);
    // Interval 2 opens with a non-trade: acc restarts at 0, deriv goes negative.
    send("S", 33, 0);              expect_both("boundary S", 0, 10, -165, 0, 10, -1165);
    send("P", 40, 5);              expect_both("P i2", 5, 10, -165, 5, 10, -1165);
    // A trade with msg_fire low and a new interval's ts must change nothing.
    send("E", 300, 999, 1'b0, 1'b0);
    expect_both("no fire", 5, 10, -165, 5, 10, -1165);
    // Intervals 3..9 are quiet and skipped; interval 10 compares with interval 2.
    send("E", 163, 7);             expect_same("skip to i10", 7, 5, -5);
    send("Q", 170, 3);             expect_both("Q i10", 7, 5, -5, 10, 5, -5);
    send("D", 200, 0);             expect_both("boundary D", 0, 7, 2, 0, 10, 5);
  endtask

  // Full-width values: deriv needs its 33rd bit in both directions.
  task automatic run_wide();
    send("E", 208, 32'hFFFF_FFF0); expect_both("wide E", 64'hFFFF_FFF0, 0, -7,
                                               64'hFFFF_FFF0, 0, -10);
    send("C", 224, 1, 1'b1);       expect_same("wide up", 1, 64'hFFFF_FFF0, 64'hFFFF_FFF0);
    send("B", 240, 5);             expect_same("wide down", 0, 1, 1 - 64'hFFFF_FFF0);
  endtask

  // Resets the DUTs, runs every scenario and prints the verdict.
  initial begin
    repeat (3) @(negedge clk);
    rst = 1'b0;
    expect_same("reset", 0, 0, 0);
    run_interval0();
    run_rollovers();
    run_wide();
    if (fails == 0) begin
      $display("PASS tb_volume_tracker: %0d checks", checks);
      $finish;
    end else begin
      $display("FAIL tb_volume_tracker: %0d of %0d checks failed", fails, checks);
      $fatal(1);
    end
  end

endmodule
