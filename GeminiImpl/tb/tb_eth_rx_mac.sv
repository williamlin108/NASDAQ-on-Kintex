`timescale 1ns / 1ps
/*
 * tb_eth_rx_mac: self-checking testbench for eth_rx_mac.
 *
 * Builds XGMII lane symbols in the testbench (CRC-32 FCS computed by a tb function), packs
 * them 8 per cycle, and checks every output beat (tdata, tkeep, tlast) against a scoreboard.
 * Covers: lane-0 and lane-4 starts with every lane transition, payload lengths giving every
 * tlast tkeep pattern (1..8 bytes), back-to-back frames at the 5-byte minimum receive IFG,
 * short and long frames, a bad FCS (FC_BAD_CRC), malformed frames (FC_BAD_CRC) and an
 * overrun (m_tready low, FC_OVERRUN per beat).
 */
module tb_eth_rx_mac;
  import tracker_pkg::*;

  localparam int TIMEOUT_CYCLES = 200000;
  localparam int MIN_IDLES      = 4;   // /T/ + 4 idles = 5-byte minimum receive IFG

  logic        clk;
  logic        rst = 1'b1;
  logic [63:0] xgmii_rxd = {8{8'h07}};
  logic [7:0]  xgmii_rxc = 8'hFF;
  logic [63:0] m_tdata;
  logic [7:0]  m_tkeep;
  logic        m_tlast, m_tvalid;
  logic        m_tready = 1'b1;
  logic        fault_req;
  fault_code_e fault_code;

  eth_rx_mac dut (.*);

  /* 100 MHz simulation clock. */
  initial clk = 1'b0;
  always #5 clk = ~clk;

  // XGMII lane symbols waiting to be driven, and the expected output beats.
  logic [7:0]  sym_d[$];
  logic        sym_c[$];
  logic [63:0] exp_d[$];
  logic [7:0]  exp_k[$];
  logic        exp_l[$];

  int checks = 0, fails = 0;
  int cycle, n_bad_crc, n_overrun, n_other_fault;   // cleared by rst

  /* Count one check and report it if it failed. */
  task automatic check(input bit ok, input string msg);
    checks++;
    if (!ok) begin
      fails++;
      $display("ERROR (cycle %0d): %s", cycle, msg);
    end
  endtask

  /* Return the IEEE 802.3 FCS (complemented reflected CRC-32) of a byte list. */
  function automatic logic [31:0] fcs32(input logic [7:0] b[$]);
    logic [31:0] c;
    c = 32'hFFFF_FFFF;
    foreach (b[j]) begin
      for (int i = 0; i < 8; i++) c = {1'b0, c[31:1]} ^ ({32{c[0] ^ b[j][i]}} & 32'hEDB8_8320);
    end
    return ~c;
  endfunction

  /* Append one XGMII lane symbol. */
  task automatic push_sym(input logic [7:0] d, input logic c);
    sym_d.push_back(d);
    sym_c.push_back(c);
  endtask

  /* Append at least min_idles idles, then more until the next symbol lands in lane. */
  task automatic push_gap(input int lane, input int min_idles);
    for (int i = 0; i < min_idles; i++) push_sym(8'h07, 1'b1);
    while ((sym_d.size() & 7) != lane) push_sym(8'h07, 1'b1);
  endtask

  /* Queue the beats the MAC must output for payload p. */
  task automatic expect_frame(input logic [7:0] p[$]);
    int len = p.size();
    for (int base = 0; base < len; base += 8) begin
      logic [63:0] d = 64'd0;
      logic [7:0]  k = 8'h00;
      for (int j = 0; j < 8; j++) begin
        if (base + j < len) begin
          d[8*j +: 8] = p[base + j];
          k[j]        = 1'b1;
        end
      end
      exp_d.push_back(d);
      exp_k.push_back(k);
      exp_l.push_back(base + 8 >= len);
    end
  endtask

  /* Append a frame with a random payload of len bytes starting in lane 0 or 4. */
  task automatic send_frame(input int len, input int lane, input bit bad_fcs);
    logic [7:0]  p[$];
    logic [31:0] fcs;
    for (int i = 0; i < len; i++) p.push_back(8'($urandom));
    fcs = fcs32(p);
    if (bad_fcs) fcs = fcs ^ 32'h0000_0100;
    push_gap(lane, MIN_IDLES);
    push_sym(8'hFB, 1'b1);
    for (int i = 0; i < 6; i++) push_sym(8'h55, 1'b0);
    push_sym(8'hD5, 1'b0);
    foreach (p[i]) push_sym(p[i], 1'b0);
    for (int i = 0; i < 4; i++) push_sym(fcs[8*i +: 8], 1'b0);
    push_sym(8'hFD, 1'b1);
    expect_frame(p);
  endtask

  /* Append a /S/ followed by a corrupted preamble and some data (no output expected). */
  task automatic send_bad_preamble(input int lane);
    push_gap(lane, MIN_IDLES);
    push_sym(8'hFB, 1'b1);
    for (int i = 0; i < 6; i++) push_sym(i == 2 ? 8'h54 : 8'h55, 1'b0);
    push_sym(8'hD5, 1'b0);
    for (int i = 0; i < 64; i++) push_sym(8'($urandom), 1'b0);
    push_sym(8'hFD, 1'b1);
  endtask

  /* Drive all queued symbols, 8 per cycle (idle-padded), then idle until the pipe drains. */
  task automatic drive_all();
    while (sym_d.size() > 0) begin
      @(negedge clk);
      for (int j = 0; j < 8; j++) begin
        if (sym_d.size() > 0) begin
          xgmii_rxd[8*j +: 8] = sym_d.pop_front();
          xgmii_rxc[j]        = sym_c.pop_front();
        end else begin
          xgmii_rxd[8*j +: 8] = 8'h07;
          xgmii_rxc[j]        = 1'b1;
        end
      end
    end
    @(negedge clk);
    xgmii_rxd = {8{8'h07}};
    xgmii_rxc = 8'hFF;
    repeat (10) @(negedge clk);
  endtask

  /* Check every output beat against the scoreboard and count fault pulses. */
  always @(posedge clk) begin
    if (rst) begin
      n_bad_crc     <= 0;
      n_overrun     <= 0;
      n_other_fault <= 0;
    end else begin
      if (m_tvalid) begin
        if (exp_d.size() == 0) begin
          check(1'b0, $sformatf("unexpected beat %h keep %b last %b", m_tdata, m_tkeep, m_tlast));
        end else begin
          logic [63:0] ed;
          logic [7:0]  ek;
          logic        el;
          ed = exp_d.pop_front();
          ek = exp_k.pop_front();
          el = exp_l.pop_front();
          check(m_tdata == ed && m_tkeep == ek && m_tlast == el,
                $sformatf("beat got %h/%b/%b exp %h/%b/%b", m_tdata, m_tkeep, m_tlast, ed, ek, el));
        end
      end
      if (fault_req) begin
        if (fault_code == FC_BAD_CRC) n_bad_crc <= n_bad_crc + 1;
        else if (fault_code == FC_OVERRUN) n_overrun <= n_overrun + 1;
        else n_other_fault <= n_other_fault + 1;
      end
    end
  end

  /* Abort if the simulation runs away. */
  always @(posedge clk) begin
    cycle <= rst ? 0 : cycle + 1;
    if (cycle > TIMEOUT_CYCLES) $fatal(1, "FAIL tb_eth_rx_mac: timeout after %0d cycles", cycle);
  end

  /* Check that all expected beats came out and the fault counters match. */
  task automatic check_phase(input string name, input int bad_crc, input int overrun);
    check(exp_d.size() == 0, $sformatf("%s: %0d expected beats missing", name, exp_d.size()));
    check(n_bad_crc == bad_crc, $sformatf("%s: FC_BAD_CRC pulses %0d exp %0d", name, n_bad_crc, bad_crc));
    check(n_overrun == overrun, $sformatf("%s: FC_OVERRUN pulses %0d exp %0d", name, n_overrun, overrun));
    check(n_other_fault == 0, $sformatf("%s: %0d unexpected fault codes", name, n_other_fault));
  endtask

  /* Run the test phases in order. */
  initial begin
    repeat (4) @(negedge clk);
    rst = 1'b0;
    repeat (2) @(negedge clk);

    // Phase 1: every tlast tkeep pattern with every lane transition (0->0, 0->4, 4->4,
    // 4->0), back to back at the minimum IFG; then short and long frames.
    for (int len = 60; len <= 67; len++) begin
      send_frame(len, 0, 1'b0);
      send_frame(len, 4, 1'b0);
      send_frame(len, 4, 1'b0);
      send_frame(len, 0, 1'b0);
    end
    for (int len = 4; len <= 20; len++) send_frame(len, (len & 1) * 4, 1'b0);
    send_frame(1500, 4, 1'b0);
    send_frame(1500, 0, 1'b0);
    drive_all();
    check_phase("good frames", 0, 0);

    // Phase 2: one bad FCS between good frames, in each start lane.
    send_frame(64, 0, 1'b0);
    send_frame(65, 4, 1'b1);
    send_frame(66, 0, 1'b0);
    send_frame(63, 0, 1'b1);
    send_frame(64, 4, 1'b0);
    drive_all();
    check_phase("bad crc", 2, 0);

    // Phase 3: malformed frames (bad preamble, runt) also raise FC_BAD_CRC; no output.
    send_bad_preamble(4);
    send_frame(64, 0, 1'b0);
    push_gap(0, MIN_IDLES);
    push_sym(8'hFB, 1'b1);
    for (int i = 0; i < 6; i++) push_sym(8'h55, 1'b0);
    push_sym(8'hD5, 1'b0);
    for (int i = 0; i < 5; i++) push_sym(8'hAA, 1'b0);  // runt: 5 bytes then /T/
    push_sym(8'hFD, 1'b1);
    send_frame(61, 4, 1'b0);
    drive_all();
    check_phase("malformed", 4, 0);

    // Phase 4: m_tready low through a 64-byte frame: one FC_OVERRUN per beat (8 beats).
    m_tready = 1'b0;
    send_frame(64, 4, 1'b0);
    drive_all();
    m_tready = 1'b1;
    send_frame(64, 0, 1'b0);
    drive_all();
    check_phase("overrun", 4, 8);

    if (fails == 0) begin
      $display("PASS tb_eth_rx_mac: %0d checks", checks);
    end else begin
      $display("FAIL tb_eth_rx_mac: %0d of %0d checks failed", fails, checks);
      $fatal(1, "tb_eth_rx_mac failed");
    end
    $finish;
  end

endmodule
