`timescale 1ns / 1ps
// Verification-only top. Feed raw ITCH bytes, one complete record at a time,
// and capture settled RTL outputs and the BRAM levels touched by that record.
// No modifications to production RTL. Trade disabled; no synthetic Q or OUCH.
/* verilator lint_off BLKSEQ */
/* verilator lint_off PROCASSINIT */
/* verilator lint_off UNUSEDSIGNAL */
module tb_orderbook_reference #(
  parameter logic [63:0] SYMBOL = "QQQ     ",
  parameter logic [31:0] OPEN_PRICE = 32'd2070000
);
  import tracker_pkg::*;
  logic clk = 0, rst = 1;
  always #5 clk = ~clk;
  logic [63:0] s_tdata = '0;
  logic [7:0] s_tkeep = '0;
  logic s_tlast = 0, s_tvalid = 0, s_tready;
  logic fault;
  fault_code_e fault_code;
  order_req_t req;
  logic req_valid, log_valid;
  log_rec_t log_rec;
  logic dbg_bid_valid, dbg_ask_valid;
  logic [31:0] dbg_bid_price, dbg_ask_price, dbg_shares_before, dbg_shares_after;
  logic [31:0] dbg_position, dbg_last;
  logic [2:0] dbg_state;
  logic signed [32:0] dbg_deriv;
  int accepted_total = 0;
  longint cycles = 0;

  tracker_core #(.SYMBOL(SYMBOL), .OPEN_PRICE(OPEN_PRICE)) dut (
    .clk, .rst, .s_tdata, .s_tkeep, .s_tlast, .s_tvalid, .s_tready,
    .ext_fault_req(1'b0), .ext_fault_code(FC_NONE), .trade_enable(1'b0),
    .req, .req_valid, .evt(ouch_evt_t'('0)), .evt_valid(1'b0),
    .log_rec, .log_valid, .fault, .fault_code,
    .dbg_bid_valid, .dbg_bid_price, .dbg_ask_valid, .dbg_ask_price,
    .dbg_shares_before, .dbg_shares_after, .dbg_state, .dbg_position,
    .dbg_last, .dbg_deriv
  );

  always @(posedge clk) begin
    cycles++;
    if (cycles > 64'd200000000) $fatal(1, "global timeout");
    if (!rst && dut.msg_fire) accepted_total++;
    if (!rst && req_valid) $fatal(1, "unexpected trading request");
  end

  task automatic send(input logic [511:0] raw, input int n);
    for (int offset = 0; offset < n; offset += 8) begin
      s_tdata = '0;
      s_tkeep = '0;
      for (int j = 0; j < 8; j++) begin
        if (offset+j < n) begin
          s_tdata[8*j +: 8] = raw[8*(offset+j) +: 8];
          s_tkeep[j] = 1'b1;
        end
      end
      s_tlast = offset+8 >= n;
      s_tvalid = 1'b1;
      do @(posedge clk); while (!s_tready);
      @(negedge clk);
    end
    s_tvalid = 0;
    s_tlast = 0;
    s_tkeep = '0;
  endtask

  // Wait for a genuinely quiet book rather than an arbitrary number of cycles.
  // 12 consecutive idle edges cover priority encoding, cooldown and delayed shift.
  task automatic settle();
    int quiet = 0;
    int waited = 0;
    while (quiet < 12) begin
      @(negedge clk);
      waited++;
      if (waited > 30000) $fatal(1, "order book failed to settle");
      if (!dut.u_order_hashmap.sweeping && !dut.msg_valid && dut.pipe_empty && !dut.d_valid && !dut.hm_hold &&
          !dut.u_level_book.s1_valid && dut.u_level_book.settled &&
          !dut.u_level_book.want_r && dut.u_level_book.cool == 0)
        quiet++;
      else quiet = 0;
    end
  endtask

  function automatic int probe(input int address);
    if (address == -1) return 0;
    if (address < 0 || address >= 2048) $fatal(1, "bad probe address %0d", address);
    return int'(dut.u_level_book.tbl[address]);
  endfunction

  initial begin
    string vectors, trace;
    int fd_in, fd_out, n, idx, p0, p1, fields, prev_accepted, total;
    logic [511:0] raw;
    longint start_cycle;
    if (!$value$plusargs("vectors=%s", vectors)) vectors = "vectors.txt";
    if (!$value$plusargs("trace=%s", trace)) trace = "rtl_trace.csv";
    fd_in = $fopen(vectors, "r");
    fd_out = $fopen(trace, "w");
    if (fd_in == 0 || fd_out == 0) $fatal(1, "cannot open vector or trace file");
    $fdisplay(fd_out, "record,base,bid_valid,bid_price,bid_shares,ask_valid,ask_price,ask_shares,probe0,probe1,accepted,fault,cycles");
    repeat (10) @(negedge clk);
    rst = 0;
    settle();
    total = 0;
    while (!$feof(fd_in)) begin
      fields = $fscanf(fd_in, "%d %d %h %d %d\n", idx, n, raw, p0, p1);
      if (fields == -1) break;
      if (fields != 5 || idx != total+1 || n < 11 || n > 64)
        $fatal(1, "bad vector at record %0d", total+1);
      start_cycle = cycles;
      prev_accepted = accepted_total;
      send(raw, n);
      settle();
      $fdisplay(fd_out, "%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d",
        idx, dut.u_level_book.window_base,
        dbg_bid_valid, dbg_bid_price, dut.bid_shares,
        dbg_ask_valid, dbg_ask_price, dut.ask_shares,
        probe(p0), probe(p1), accepted_total-prev_accepted, fault_code, cycles-start_cycle);
      total++;
      if (fault) begin
        $fflush(fd_out);
        $fatal(1, "fault %s at record %0d (see trace)", fault_code.name(), idx);
      end
    end
    $fclose(fd_in);
    $fclose(fd_out);
    $display("CAPTURE COMPLETE: %0d records; compare with Python before declaring PASS", total);
    $finish;
  end
endmodule
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on PROCASSINIT */
/* verilator lint_on BLKSEQ */
