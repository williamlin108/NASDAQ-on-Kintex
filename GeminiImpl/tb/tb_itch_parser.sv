`timescale 1ns / 1ps
/*
 * tb_itch_parser: self-checking testbench for itch_parser.
 *
 * Builds ITCH 5.0 messages byte by byte, sends them as 64-bit AXI-Stream beats and
 * compares every field of each decoded message. Covers: one directed message per passed
 * type (A F E C X D U P Q B S H), R latching (another symbol's R first, later Rs ignored),
 * filtering before the R and of other locates, unknown types dropped, a message longer
 * than the capture, and output back-pressure holding data stable.
 */

module tb_itch_parser;
  import tracker_pkg::*;

  localparam logic [15:0] OUR_LOC   = 16'd7;
  localparam logic [15:0] OTHER_LOC = 16'd5;

  logic        clk;
  logic        rst = 1'b1;
  logic [63:0] s_tdata = '0;
  logic [7:0]  s_tkeep = '0;
  logic        s_tlast = 1'b0;
  logic        s_tvalid = 1'b0;
  logic        s_tready;
  itch_msg_t   m_msg;
  logic        m_valid;
  logic        m_ready = 1'b1;
  logic [15:0] our_locate;
  logic        locate_valid;

  itch_parser #(.SYMBOL("AAPL    ")) dut (.*);

  // Free-running 100 MHz clock.
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // Cycle-timeout guard so a hung handshake cannot stall the run.
  initial begin
    #200us;
    $fatal(1, "FAIL tb_itch_parser: timeout");
  end

  // ---------------------------------------------------------------------------
  // Checking
  // ---------------------------------------------------------------------------
  int checks = 0;
  int fails  = 0;
  itch_msg_t got[$];

  // Records every message that leaves the parser (sampled before the edge's updates).
  always @(posedge clk) begin
    if (!rst && m_valid && m_ready) got.push_back(m_msg);
  end

  // Counts one check and reports it when it fails.
  task automatic check(input logic ok, input string what);
    checks++;
    if (!ok) begin
      fails++;
      $display("  check failed: %s", what);
    end
  endtask

  // Compares every field of the oldest output message against exp.
  task automatic expect_msg(input itch_msg_t exp, input string name);
    itch_msg_t g;
    check(got.size() == 1, $sformatf("%s: %0d outputs, expected 1", name, got.size()));
    if (got.size() == 0) return;
    g = got.pop_front();
    check(g.mtype == exp.mtype, $sformatf("%s mtype %h", name, g.mtype));
    check(g.ts == exp.ts, $sformatf("%s ts %h", name, g.ts));
    check(g.ref_num == exp.ref_num, $sformatf("%s ref_num %h", name, g.ref_num));
    check(g.new_ref == exp.new_ref, $sformatf("%s new_ref %h", name, g.new_ref));
    check(g.side == exp.side, $sformatf("%s side %b", name, g.side));
    check(g.price == exp.price, $sformatf("%s price %h", name, g.price));
    check(g.shares == exp.shares, $sformatf("%s shares %h", name, g.shares));
    check(g.printable == exp.printable, $sformatf("%s printable %b", name, g.printable));
    check(g.code == exp.code, $sformatf("%s code %h", name, g.code));
  endtask

  // Checks that nothing came out of the parser.
  task automatic expect_none(input string name);
    check(got.size() == 0, $sformatf("%s: %0d outputs, expected 0", name, got.size()));
    got.delete();
  endtask

  // Returns an expected message with only type and timestamp set.
  function automatic itch_msg_t mk(input logic [7:0] t, input logic [47:0] ts);
    itch_msg_t m;
    m       = '0;
    m.mtype = t;
    m.ts    = ts;
    return m;
  endfunction

  // ---------------------------------------------------------------------------
  // Message building and sending
  // ---------------------------------------------------------------------------
  logic [7:0] mb[64];   // message bytes
  int         mlen;     // message length in bytes

  // Starts a message: zeroes the buffer and writes the common header.
  task automatic start_msg(input logic [7:0] t, input logic [15:0] loc, input logic [47:0] ts,
                           input int len);
    for (int i = 0; i < 64; i++) mb[i] = 8'h00;
    mlen  = len;
    mb[0] = t;
    put(1, 2, 64'(loc));
    put(3, 2, 64'h0bad);   // tracking number: not decoded, nonzero to catch offset errors
    put(5, 6, 64'(ts));
  endtask

  // Writes the low n bytes of v big-endian at offset off.
  task automatic put(input int off, input int n, input logic [63:0] v);
    for (int i = 0; i < n; i++) mb[off + i] = v[8*(n-1-i) +: 8];
  endtask

  // Writes a 32-bit field big-endian at offset off.
  task automatic put4(input int off, input logic [31:0] v);
    put(off, 4, {32'h0, v});
  endtask

  // Writes a 64-bit field big-endian at offset off.
  task automatic put8(input int off, input logic [63:0] v);
    put(off, 8, v);
  endtask

  // Fills [off, off+n) with a byte value (alpha padding, match numbers, ...).
  task automatic fill(input int off, input int n, input logic [7:0] v);
    for (int i = 0; i < n; i++) mb[off + i] = v;
  endtask

  // Sends the built message as beats; unkept bytes of the last beat carry garbage.
  task automatic send_msg();
    int nbeats;
    nbeats = (mlen + 7) >> 3;
    for (int k = 0; k < nbeats; k++) begin
      @(negedge clk);
      for (int j = 0; j < 8; j++) begin
        if (8*k + j < mlen) begin
          s_tdata[8*j +: 8] = mb[8*k + j];
          s_tkeep[j]        = 1'b1;
        end else begin
          s_tdata[8*j +: 8] = 8'hEE;
          s_tkeep[j]        = 1'b0;
        end
      end
      s_tlast  = (k == nbeats - 1);
      s_tvalid = 1'b1;
      // s_tready is stable at the negedge (m_ready only changes right after a posedge),
      // so the beat transfers at the next posedge.
      while (!s_tready) @(negedge clk);
      @(posedge clk);
    end
    @(negedge clk);
    s_tvalid = 1'b0;
    s_tlast  = 1'b0;
  endtask

  // Waits a few cycles so the last message has left the parser.
  task automatic settle();
    repeat (3) @(posedge clk);
  endtask

  // ---------------------------------------------------------------------------
  // Message builders (ITCH 5.0 layouts)
  // ---------------------------------------------------------------------------

  // Builds an Add (A, or F with an MPID) message.
  task automatic build_add(input logic [7:0] t, input logic [15:0] loc, input logic [47:0] ts,
                           input logic [63:0] rf, input logic [7:0] side, input logic [31:0] sh,
                           input logic [31:0] px);
    start_msg(t, loc, ts, (t == "F") ? 40 : 36);
    put8(11, rf);
    mb[19] = side;
    put4(20, sh);
    put8(24, "AAPL    ");
    put4(32, px);
    if (t == "F") put4(36, "MPID");
  endtask

  // Builds an R stock directory message for the given symbol.
  task automatic build_r(input logic [15:0] loc, input logic [63:0] sym);
    start_msg("R", loc, 48'd1000, 39);
    put8(11, sym);
    fill(19, 20, "Q");
  endtask

  // Builds a message of an unknown/ignored type with nonzero filler.
  task automatic build_other(input logic [7:0] t, input logic [15:0] loc, input int len);
    start_msg(t, loc, 48'd5, len);
    fill(11, len - 11, 8'h5A);
  endtask

  // ---------------------------------------------------------------------------
  // Test sections
  // ---------------------------------------------------------------------------

  // Before any R: stock messages are dropped and S still passes.
  task automatic test_before_r();
    itch_msg_t e;
    check(!locate_valid, "locate_valid low after reset");
    build_add("A", OUR_LOC, 48'd10, 64'd1, "B", 32'd100, 32'd1000000);
    send_msg(); settle();
    expect_none("A before R");
    start_msg("S", 16'd0, 48'h0102_0304_0506, 12);
    mb[11] = "O";
    send_msg(); settle();
    e = mk("S", 48'h0102_0304_0506); e.code = "O";
    expect_msg(e, "S before R");
  endtask

  // R latching: another symbol first, then ours, then a later R for ours is ignored.
  task automatic test_r_latch();
    build_r(OTHER_LOC, "MSFT    ");
    send_msg(); settle();
    expect_none("R MSFT");
    check(!locate_valid, "R for another symbol does not latch");
    build_r(OUR_LOC, "AAPL    ");
    send_msg(); settle();
    expect_none("R AAPL");
    check(locate_valid, "R AAPL sets locate_valid");
    check(our_locate == OUR_LOC, $sformatf("our_locate %0d", our_locate));
    build_r(16'd9, "AAPL    ");
    send_msg(); settle();
    expect_none("second R AAPL");
    check(our_locate == OUR_LOC, "second R AAPL ignored");
  endtask

  // Sends one directed message of each passed type with our locate and checks every field.
  task automatic test_each_type();
    itch_msg_t e;

    build_add("A", OUR_LOC, 48'hA1A2_A3A4_A5A6, 64'h1112_1314_1516_1718, "B", 32'h2122_2324,
              32'h3132_3334);
    send_msg(); settle();
    e = mk("A", 48'hA1A2_A3A4_A5A6); e.ref_num = 64'h1112_1314_1516_1718; e.side = 1'b1;
    e.shares = 32'h2122_2324; e.price = 32'h3132_3334;
    expect_msg(e, "A");

    build_add("F", OUR_LOC, 48'hF1F2_F3F4_F5F6, 64'h4142_4344_4546_4748, "S", 32'h0000_0123,
              32'h0001_86A0);
    send_msg(); settle();
    e = mk("F", 48'hF1F2_F3F4_F5F6); e.ref_num = 64'h4142_4344_4546_4748; e.side = 1'b0;
    e.shares = 32'h0000_0123; e.price = 32'h0001_86A0;
    expect_msg(e, "F");

    start_msg("E", OUR_LOC, 48'h0000_0000_0E0E, 31);
    put8(11, 64'h5152_5354_5556_5758); put4(19, 32'h6162_6364); fill(23, 8, 8'h77);
    send_msg(); settle();
    e = mk("E", 48'h0000_0000_0E0E); e.ref_num = 64'h5152_5354_5556_5758; e.shares = 32'h6162_6364;
    expect_msg(e, "E");

    start_msg("C", OUR_LOC, 48'h0000_0000_0C0C, 36);
    put8(11, 64'h0102_0304_0506_0708); put4(19, 32'd250); fill(23, 8, 8'h77);
    mb[31] = "Y"; put4(32, 32'h0BAD_CAFE);
    send_msg(); settle();
    e = mk("C", 48'h0000_0000_0C0C); e.ref_num = 64'h0102_0304_0506_0708; e.shares = 32'd250;
    e.printable = 1'b1; e.price = 32'h0BAD_CAFE;
    expect_msg(e, "C printable Y");

    start_msg("C", OUR_LOC, 48'h0000_0000_0C0D, 36);
    put8(11, 64'd77); put4(19, 32'd5); fill(23, 8, 8'h77); mb[31] = "N"; put4(32, 32'd99);
    send_msg(); settle();
    e = mk("C", 48'h0000_0000_0C0D); e.ref_num = 64'd77; e.shares = 32'd5; e.price = 32'd99;
    expect_msg(e, "C printable N");

    start_msg("X", OUR_LOC, 48'h0000_0000_0A0A, 23);
    put8(11, 64'h8182_8384_8586_8788); put4(19, 32'h9192_9394);
    send_msg(); settle();
    e = mk("X", 48'h0000_0000_0A0A); e.ref_num = 64'h8182_8384_8586_8788; e.shares = 32'h9192_9394;
    expect_msg(e, "X");

    start_msg("D", OUR_LOC, 48'h0000_0000_0D0D, 19);
    put8(11, 64'hD1D2_D3D4_D5D6_D7D8);
    send_msg(); settle();
    e = mk("D", 48'h0000_0000_0D0D); e.ref_num = 64'hD1D2_D3D4_D5D6_D7D8;
    expect_msg(e, "D");

    start_msg("U", OUR_LOC, 48'h0000_0000_0B0B, 35);
    put8(11, 64'hC1C2_C3C4_C5C6_C7C8); put8(19, 64'hE1E2_E3E4_E5E6_E7E8);
    put4(27, 32'h1A1B_1C1D); put4(31, 32'h2A2B_2C2D);
    send_msg(); settle();
    e = mk("U", 48'h0000_0000_0B0B); e.ref_num = 64'hC1C2_C3C4_C5C6_C7C8;
    e.new_ref = 64'hE1E2_E3E4_E5E6_E7E8; e.shares = 32'h1A1B_1C1D; e.price = 32'h2A2B_2C2D;
    expect_msg(e, "U");

    start_msg("P", OUR_LOC, 48'h0000_0000_0F0F, 44);
    put8(11, 64'd0); mb[19] = "B"; put4(20, 32'd300); put8(24, "AAPL    ");
    put4(32, 32'd1500000); fill(36, 8, 8'h66);
    send_msg(); settle();
    e = mk("P", 48'h0000_0000_0F0F); e.side = 1'b1; e.shares = 32'd300; e.price = 32'd1500000;
    expect_msg(e, "P");

    start_msg("Q", OUR_LOC, 48'h0000_0000_1010, 40);
    put8(11, 64'hFFFF_FFFF_0001_E240); put8(19, "AAPL    "); put4(27, 32'd1234500);
    fill(31, 8, 8'h77); mb[39] = "O";
    send_msg(); settle();
    e = mk("Q", 48'h0000_0000_1010); e.shares = 32'h0001_E240; e.price = 32'd1234500;
    e.code = "O";
    expect_msg(e, "Q");

    start_msg("B", OUR_LOC, 48'h0000_0000_1111, 19);
    fill(11, 8, 8'h77);
    send_msg(); settle();
    expect_msg(mk("B", 48'h0000_0000_1111), "B");

    start_msg("S", OUR_LOC, 48'h0000_0000_1212, 12);
    mb[11] = "M";
    send_msg(); settle();
    e = mk("S", 48'h0000_0000_1212); e.code = "M";
    expect_msg(e, "S");

    start_msg("H", OUR_LOC, 48'h0000_0000_1313, 25);
    put8(11, "AAPL    "); mb[19] = "H"; mb[20] = " "; fill(21, 4, "X");
    send_msg(); settle();
    e = mk("H", 48'h0000_0000_1313); e.code = "H";
    expect_msg(e, "H");
  endtask

  // Every stock type with another stock's locate is dropped; S with any locate passes.
  task automatic test_other_locate();
    logic [7:0] types[11] = '{"A", "F", "E", "C", "X", "D", "U", "P", "Q", "B", "H"};
    itch_msg_t  e;
    foreach (types[i]) begin
      start_msg(types[i], OTHER_LOC, 48'd20, 40);
      fill(11, 29, 8'h33);
      send_msg(); settle();
      expect_none($sformatf("%s other locate", types[i]));
    end
    start_msg("S", OTHER_LOC, 48'd21, 12);
    mb[11] = "Q";
    send_msg(); settle();
    e = mk("S", 48'd21); e.code = "Q";
    expect_msg(e, "S other locate");
  endtask

  // Types outside the handled list are dropped even with our locate.
  task automatic test_unknown_types();
    build_other("N", OUR_LOC, 20); send_msg(); settle(); expect_none("N");
    build_other("L", OUR_LOC, 26); send_msg(); settle(); expect_none("L");
    build_other("Y", OUR_LOC, 20); send_msg(); settle(); expect_none("Y");
    build_other("I", OUR_LOC, 50); send_msg(); settle(); expect_none("I");
    build_other("Z", OUR_LOC, 16); send_msg(); settle(); expect_none("Z");
  endtask

  // A message longer than the capture still decodes, and the next one starts clean.
  task automatic test_long_then_short();
    itch_msg_t e;
    build_add("A", OUR_LOC, 48'd30, 64'd42, "S", 32'd10, 32'd20);
    mlen = 60;
    fill(36, 24, 8'hCC);
    send_msg(); settle();
    e = mk("A", 48'd30); e.ref_num = 64'd42; e.shares = 32'd10; e.price = 32'd20;
    expect_msg(e, "A 60 bytes");
    start_msg("D", OUR_LOC, 48'd31, 19);
    put8(11, 64'd43);
    send_msg(); settle();
    e = mk("D", 48'd31); e.ref_num = 64'd43;
    expect_msg(e, "D after long A");
  endtask

  // With m_ready low the output stays valid and stable and input is stalled.
  task automatic test_backpressure();
    itch_msg_t e1, e2, held;
    bit        stable;
    bit        stalled;
    @(posedge clk);
    #1 m_ready = 1'b0;
    build_add("A", OUR_LOC, 48'd40, 64'd500, "B", 32'd111, 32'd222);
    send_msg();
    repeat (2) @(negedge clk);
    check(m_valid, "backpressure: m_valid held high");
    held = m_msg;
    e1 = mk("A", 48'd40); e1.ref_num = 64'd500; e1.side = 1'b1; e1.shares = 32'd111;
    e1.price = 32'd222;
    e2 = mk("X", 48'd41); e2.ref_num = 64'd500; e2.shares = 32'd11;
    stable  = 1'b1;
    stalled = 1'b1;
    fork
      begin
        // Second message queued behind the stalled one.
        start_msg("X", OUR_LOC, 48'd41, 23);
        put8(11, 64'd500); put4(19, 32'd11);
        send_msg();
      end
      begin
        repeat (10) begin
          @(negedge clk);
          if (!m_valid || m_msg != held) stable = 1'b0;
          if (s_tready) stalled = 1'b0;
        end
        // Change m_ready just after a posedge so s_tready is settled when send_msg
        // samples it at the negedge.
        @(posedge clk);
        #1 m_ready = 1'b1;
      end
    join
    check(held == e1, "backpressure: held message is the A");
    check(stable, "backpressure: m_valid and m_msg stable while m_ready low");
    check(stalled, "backpressure: s_tready low while a message waits");
    settle();
    check(got.size() == 2, $sformatf("backpressure: %0d outputs, expected 2", got.size()));
    if (got.size() == 2) begin
      check(got[0] == e1, "backpressure: first output is the A");
      check(got[1] == e2, $sformatf("backpressure: second output is the X (%h)", got[1]));
    end
    got.delete();
  endtask

  // Runs every test section and prints the summary line.
  initial begin
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst = 1'b0;
    test_before_r();
    test_r_latch();
    test_each_type();
    test_other_locate();
    test_unknown_types();
    test_long_then_short();
    test_backpressure();
    if (fails == 0) begin
      $display("PASS tb_itch_parser: %0d checks", checks);
      $finish;
    end else begin
      $display("FAIL tb_itch_parser: %0d of %0d checks failed", fails, checks);
      $fatal(1);
    end
  end

endmodule
