`timescale 1ns / 1ps
/*
 * tb_spread_logger: self-checking testbench for spread_logger.
 *
 * Steps the inputs through changes of each logged field (both_sides, spread, before,
 * after), changes that must not log (ts only, prices moving with the same spread, one
 * side missing), a one-cycle glitch, and changes after fault. A monitor collects every
 * rec_valid pulse; at the end the collected records must equal the expected list exactly,
 * so a missing, extra or duplicated record fails.
 */

module tb_spread_logger;
  import tracker_pkg::*;

  logic        clk;
  logic        rst = 1'b1;
  logic        fault = 1'b0;
  logic [47:0] ts = '0;
  logic        bid_valid = 1'b0, ask_valid = 1'b0;
  logic [31:0] bid_price = '0, ask_price = '0;
  logic [31:0] shares_before = '0, shares_after = '0;
  log_rec_t    rec;
  logic        rec_valid;

  log_rec_t got[$];
  log_rec_t exp[$];
  int checks = 0;
  int fails  = 0;
  log_rec_t got_fault[$];  // records emitted while fault was high (must stay empty)

  spread_logger dut (
    .clk, .rst, .fault, .ts, .bid_valid, .bid_price, .ask_valid, .ask_price,
    .shares_before, .shares_after, .rec, .rec_valid);

  // Free-running 10 ns clock.
  always begin
    clk = 1'b0; #5;
    clk = 1'b1; #5;
  end

  // Ends the run if the sequence hangs.
  initial begin
    #100000;
    $display("FAIL tb_spread_logger: timeout");
    $fatal(1);
  end

  // Collects every emitted record, sampled mid-cycle; counts any emitted under fault.
  always @(negedge clk) begin
    if (!rst && rec_valid) begin
      got.push_back(rec);
      if (fault) got_fault.push_back(rec);
    end
  end

  // Builds one expected record.
  function automatic log_rec_t mk(input logic [47:0] t, input bit both,
                                  input logic [31:0] spread, input logic [31:0] n_before,
                                  input logic [31:0] n_after);
    mk.ts            = t;
    mk.both_sides    = both;
    mk.spread        = spread;
    mk.shares_before = n_before;
    mk.shares_after  = n_after;
  endfunction

  // Holds the current inputs at timestamp t for n cycles; called at a negedge, so ts
  // changes together with the fields set just before the call.
  task automatic hold(input logic [47:0] t, input int n = 3);
    ts = t;
    repeat (n) @(negedge clk);
  endtask

  // Compares one value with its expectation and counts the result.
  task automatic check(input string what, input longint got_v, input longint exp_v);
    checks++;
    if (got_v != exp_v) begin
      fails++;
      $display("  MISMATCH %s: got %0d expected %0d", what, got_v, exp_v);
    end
  endtask

  // Normal path: each field changes in turn, plus changes that must stay silent.
  task automatic run_changes();
    bid_valid = 1'b1; bid_price = 32'd1000000;
    hold(10);                                   // one side only: still all zero, silent
    ask_valid = 1'b1; ask_price = 32'd1000100;
    hold(20); exp.push_back(mk(20, 1, 100, 0, 0));
    hold(30);                                   // ts alone changes: silent
    shares_before = 32'd300;
    hold(40); exp.push_back(mk(40, 1, 100, 300, 0));
    shares_after = 32'd200;
    hold(50); exp.push_back(mk(50, 1, 100, 300, 200));
    bid_price = 32'd999900; ask_price = 32'd1000000;
    hold(60);                                   // book moved, same spread: silent
    ask_price = 32'd1000200;
    hold(70); exp.push_back(mk(70, 1, 300, 300, 200));
    ask_valid = 1'b0;
    hold(80); exp.push_back(mk(80, 0, 0, 300, 200));
    ask_valid = 1'b1; bid_valid = 1'b0;
    hold(90);                                   // still one side only: silent
    bid_valid = 1'b1;
    hold(100); exp.push_back(mk(100, 1, 300, 300, 200));
  endtask

  // A field that changes for a single cycle logs both edges.
  task automatic run_glitch();
    shares_before = 32'd301;
    hold(110, 1); exp.push_back(mk(110, 1, 300, 301, 200));
    shares_before = 32'd300;
    hold(111); exp.push_back(mk(111, 1, 300, 300, 200));
  endtask

  // Fault: changes in every field after fault rises must log nothing.
  task automatic run_fault();
    fault = 1'b1; shares_before = 32'd500;
    hold(120);
    shares_after = 32'd7;
    hold(130);
    ask_price = 32'd1000500;
    hold(140);
    bid_valid = 1'b0;
    hold(150, 5);
  endtask

  // Checks the collected records against the expected list, field by field.
  task automatic compare_records();
    check("record count", longint'(got.size()), longint'(exp.size()));
    for (int i = 0; i < exp.size() && i < got.size(); i++) begin
      check($sformatf("rec %0d ts", i), longint'(got[i].ts), longint'(exp[i].ts));
      check($sformatf("rec %0d both_sides", i), longint'(got[i].both_sides),
            longint'(exp[i].both_sides));
      check($sformatf("rec %0d spread", i), longint'(got[i].spread),
            longint'(exp[i].spread));
      check($sformatf("rec %0d before", i), longint'(got[i].shares_before),
            longint'(exp[i].shares_before));
      check($sformatf("rec %0d after", i), longint'(got[i].shares_after),
            longint'(exp[i].shares_after));
    end
    check("records under fault", longint'(got_fault.size()), 0);
  endtask

  // Resets the DUT, runs every scenario and prints the verdict.
  initial begin
    repeat (3) @(negedge clk);
    rst = 1'b0;
    hold(5);                                    // empty book after reset: silent
    run_changes();
    run_glitch();
    run_fault();
    compare_records();
    if (fails == 0) begin
      $display("PASS tb_spread_logger: %0d checks", checks);
      $finish;
    end else begin
      $display("FAIL tb_spread_logger: %0d of %0d checks failed", fails, checks);
      $fatal(1);
    end
  end

endmodule
