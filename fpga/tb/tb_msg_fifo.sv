`timescale 1ns / 1ps
/*
 * tb_msg_fifo: self-checking testbench for msg_fifo (DEPTH 16 here, so full is reached).
 *
 * A scoreboard queue holds every beat accepted at s_*; every beat at m_* must match its head
 * (data, keep, last). Covered:
 *   - bypass: with the FIFO empty and m_tready high, a beat comes out in the same cycle;
 *   - random s_tvalid / m_tready, beats with keep 1..8 bytes (low bytes, as udp_mold_parser);
 *   - a long m_tready-low stall that fills the RAM: s_tready drops, nothing is lost;
 *   - draining a backlog at one beat per cycle once m_tready is high again;
 *   - rst in the middle of a backlog empties it.
 */
module tb_msg_fifo;

  localparam int DEPTH     = 16;
  localparam int MAX_CYCLE = 200000;

  logic        clk;
  logic        rst = 1'b1;
  logic [63:0] s_tdata = '0;
  logic [7:0]  s_tkeep = 8'hFF;
  logic        s_tlast = 1'b0;
  logic        s_tvalid = 1'b0;
  logic        s_tready;
  logic [63:0] m_tdata;
  logic [7:0]  m_tkeep;
  logic        m_tlast;
  logic        m_tvalid;
  logic        m_tready = 1'b0;

  int checks = 0;
  int fails = 0;
  int out_beats;                 // 2-state: starts at 0
  logic [72:0] sb[$];             // {last, keep, data} accepted, not yet seen at m_*

  initial begin
    clk = 1'b0;
    forever #3.2 clk = ~clk;
  end

  msg_fifo #(.DEPTH(DEPTH)) dut (.*);

  /* Record one check result and print failures. */
  task automatic check(input bit ok, input string what);
    checks++;
    if (!ok) begin
      fails++;
      if (fails <= 20) $display("FAIL: %s (t=%0t)", what, $time);
    end
  endtask

  // Scoreboard: inputs are pushed and outputs compared at each posedge.
  always @(posedge clk) begin
    if (rst) begin
      sb.delete();
    end else begin
      // input first: in bypass the same beat enters and leaves in one cycle
      if (s_tvalid && s_tready) sb.push_back({s_tlast, s_tkeep, s_tdata});
      if (m_tvalid && m_tready) begin
        out_beats <= out_beats + 1;
        if (sb.size() == 0) begin
          check(1'b0, "beat out of an empty FIFO");
        end else begin
          check({m_tlast, m_tkeep, m_tdata} == sb[0],
                $sformatf("beat %0d: got %h expected %h", out_beats,
                          {m_tlast, m_tkeep, m_tdata}, sb[0]));
          void'(sb.pop_front());
        end
      end
    end
  end

  /* Put a random beat (keep = bytes 0..n-1) on the input. */
  task automatic rand_beat();
    int n = $urandom_range(8, 1);
    s_tdata = {$urandom, $urandom};
    s_tkeep = 8'hFF >> (8 - n);
    s_tlast = ($urandom_range(3) == 0);
  endtask

  /* Bypass: with everything empty, a beat appears at m_* in the same cycle. */
  task automatic test_bypass();
    m_tready = 1'b1;
    for (int i = 0; i < 20; i++) begin
      rand_beat();
      s_tvalid = 1'b1;
      #1;
      check(m_tvalid && m_tdata == s_tdata && m_tkeep == s_tkeep && m_tlast == s_tlast,
            "bypass: input visible at the output in the same cycle");
      @(negedge clk);
    end
    s_tvalid = 1'b0;
    @(negedge clk);
  endtask

  /* Random valid and ready for many cycles. */
  task automatic test_random();
    for (int i = 0; i < 20000; i++) begin
      if (!s_tvalid || s_tready) begin
        s_tvalid = ($urandom_range(3) != 0);
        if (s_tvalid) rand_beat();
      end
      m_tready = ($urandom_range(3) != 0);
      @(negedge clk);
    end
    s_tvalid = 1'b0;
    m_tready = 1'b1;
    repeat (DEPTH + 10) @(negedge clk);
    check(sb.size() == 0, "random: everything came out");
  endtask

  /* Fill to full with m_tready low, then drain at one beat per cycle. */
  task automatic test_full_drain();
    int start;
    m_tready = 1'b0;
    s_tvalid = 1'b1;
    rand_beat();
    for (int i = 0; i < 4 * DEPTH; i++) begin
      @(negedge clk);
      if (s_tready || i == 0) rand_beat();
    end
    check(!s_tready, "full: s_tready is low");
    check(sb.size() >= DEPTH, $sformatf("full: holds at least DEPTH beats (%0d)", sb.size()));
    s_tvalid = 1'b0;
    m_tready = 1'b1;
    start = out_beats;
    // two cycles for the first RAM read to reach the output queue, then one per cycle
    repeat (sb.size() + 2) @(negedge clk);
    check(sb.size() == 0, "drain: backlog empty");
    check(out_beats - start >= DEPTH, "drain: one beat per cycle");
  endtask

  /* rst in the middle of a backlog empties the FIFO. */
  task automatic test_reset();
    m_tready = 1'b0;
    s_tvalid = 1'b1;
    for (int i = 0; i < DEPTH / 2; i++) begin
      rand_beat();
      @(negedge clk);
    end
    s_tvalid = 1'b0;
    rst = 1'b1;
    @(negedge clk);
    rst = 1'b0;
    #1;
    check(!m_tvalid && s_tready, "reset: empty and ready");
    m_tready = 1'b1;
    repeat (5) @(negedge clk);
    check(sb.size() == 0, "reset: nothing comes out afterwards");
  endtask

  initial begin
    repeat (3) @(negedge clk);
    rst = 1'b0;
    @(negedge clk);
    test_bypass();
    test_random();
    test_full_drain();
    test_random();
    test_reset();
    test_random();
    check(out_beats > 20000, $sformatf("traffic flowed (%0d beats)", out_beats));
    if (fails == 0) begin
      $display("PASS tb_msg_fifo: %0d checks", checks);
    end else begin
      $display("FAIL tb_msg_fifo: %0d of %0d checks failed", fails, checks);
      $fatal(1);
    end
    $finish;
  end

  initial begin
    repeat (MAX_CYCLE) @(posedge clk);
    $display("FAIL tb_msg_fifo: timeout");
    $fatal(1);
  end

endmodule
