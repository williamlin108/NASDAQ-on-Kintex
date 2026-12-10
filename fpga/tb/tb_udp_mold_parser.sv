`timescale 1ns / 1ps
/*
 * tb_udp_mold_parser: self-checking testbench for udp_mold_parser.
 *
 * Builds Ethernet/IPv4/UDP/MoldUDP64 frames byte by byte, drives them as 64-bit beats and
 * compares every output message byte-for-byte with the messages put into matching frames.
 * Covers: one message, several mixed-length messages per packet (D=19, A=36, F=40, E=31,
 * U=35 so every alignment occurs), messages spanning beats, trailing padding, frames that
 * end exactly on the last message, heartbeats (count 0), end of session (count 0xFFFF),
 * wrong EtherType / IHL / protocol / port frames (dropped), back-to-back frames, random
 * m_tready back-pressure, a sequence gap (FC_SEQ_GAP), and line rate: beats every cycle
 * inside a frame and 2 idle cycles between frames with tready ignored, as eth_rx_mac drives
 * it, where any beat meeting s_tready low counts as an overrun.
 */

module tb_udp_mold_parser;
  import tracker_pkg::*;

  localparam logic [15:0] PORT      = 16'd12345;
  localparam int          MAX_CYCLE = 200000;

  typedef logic [7:0] bytes_t[$];

  logic        clk;
  logic        rst = 1'b1;
  logic [63:0] s_tdata = '0;
  logic [7:0]  s_tkeep = '0;
  logic        s_tlast = 1'b0;
  logic        s_tvalid = 1'b0;
  logic        s_tready;
  logic [63:0] m_tdata;
  logic [7:0]  m_tkeep;
  logic        m_tlast;
  logic        m_tvalid;
  logic        m_tready;            // driven from the first negedge (rst is high then)
  logic        fault_req;
  fault_code_e fault_code;

  udp_mold_parser #(.UDP_PORT(PORT)) dut (.*);

  always #5 clk = ~clk;

  int     checks = 0;
  int     fails  = 0;
  int     cycles;              // int starts at 0
  int     fault_count;
  bit     gap_armed = 1'b0;    // the gap frame is being sent, a fault is now expected
  bit     ready_random = 1'b1; // m_tready random (1) or always high (0)
  bit     s_hs;                // an input handshake happened at the last posedge
  bit     line_rate = 1'b0;    // drive like eth_rx_mac: a beat every cycle, tready ignored
  int     overruns;            // beats presented in line-rate mode while s_tready was low
  int     frame_no;            // frames sent so far (for failure messages)
  bytes_t expect_q[$];         // messages that must come out, in order
  bytes_t cur_msg;             // output message being collected
  logic [63:0] seq_next = 64'd1000;

  // Records one check result and prints a message on failure.
  task automatic check(input bit ok, input string what);
    checks++;
    if (!ok) begin
      fails++;
      $display("FAIL: %s (t=%0t)", what, $time);
    end
  endtask

  // Appends a big-endian 16-bit value to a byte queue.
  function automatic void put16(ref bytes_t f, input logic [15:0] v);
    f.push_back(v[15:8]);
    f.push_back(v[7:0]);
  endfunction

  // Returns a random ITCH-like message of the given type and length.
  function automatic bytes_t make_msg(input logic [7:0] mtype, input int len);
    bytes_t m;
    m.push_back(mtype);
    for (int i = 1; i < len; i++) m.push_back(8'($urandom));
    return m;
  endfunction

  // Returns a random short message (S, D, X, H) with its real length.
  function automatic bytes_t rand_short_msg();
    unique case ($urandom_range(3))
      0:       return make_msg("S", 12);
      1:       return make_msg("D", 19);
      2:       return make_msg("X", 23);
      default: return make_msg("H", 25);
    endcase
  endfunction

  // Returns a random message of one of the types D, A, F, E, U with its real length.
  function automatic bytes_t rand_msg();
    unique case ($urandom_range(4))
      0:       return make_msg("D", 19);
      1:       return make_msg("A", 36);
      2:       return make_msg("F", 40);
      3:       return make_msg("E", 31);
      default: return make_msg("U", 35);
    endcase
  endfunction

  // Builds a whole frame: headers (with optional field corruption), messages, padding.
  function automatic bytes_t make_frame(input logic [15:0] ethertype, input logic [7:0] ihl,
                                        input logic [7:0] proto, input logic [15:0] port,
                                        input logic [63:0] seq, input logic [15:0] count,
                                        input bytes_t msgs[$], input int pad);
    bytes_t f;
    for (int i = 0; i < 12; i++) f.push_back(8'($urandom));     // MAC addresses
    put16(f, ethertype);
    f.push_back(ihl);
    f.push_back(8'h00);                                         // DSCP
    put16(f, 16'h0000);                                         // total length (unchecked)
    put16(f, 16'h1234);                                         // id
    put16(f, 16'h4000);                                         // flags
    f.push_back(8'd64);                                         // TTL
    f.push_back(proto);
    put16(f, 16'h0000);                                         // checksum (unchecked)
    for (int i = 0; i < 8; i++) f.push_back(8'($urandom));      // IP addresses
    put16(f, 16'd5000);                                         // UDP source port
    put16(f, port);
    put16(f, 16'h0000);                                         // UDP length
    put16(f, 16'h0000);                                         // UDP checksum
    for (int i = 0; i < 10; i++) f.push_back("S");              // session
    for (int i = 7; i >= 0; i--) f.push_back(seq[8*i +: 8]);
    put16(f, count);
    foreach (msgs[j]) begin
      put16(f, 16'(msgs[j].size()));
      foreach (msgs[j][b]) f.push_back(msgs[j][b]);
    end
    for (int i = 0; i < pad; i++) f.push_back(8'h00);
    return f;
  endfunction

  // Drives one frame as beats, waiting for each handshake; inputs change only at negedge.
  task automatic send_frame(input bytes_t f);
    int i = 0;
    frame_no++;
    while (i < f.size()) begin
      s_tdata = '0;
      s_tkeep = '0;
      for (int k = 0; k < 8; k++) begin
        if (i + k < f.size()) begin
          s_tdata[8*k +: 8] = f[i + k];
          s_tkeep[k]        = 1'b1;
        end
      end
      s_tlast  = (i + 8 >= f.size());
      s_tvalid = 1'b1;
      if (line_rate) @(negedge clk);
      else do @(negedge clk); while (!s_hs);
      i += 8;
    end
    s_tvalid = 1'b0;
    s_tlast  = 1'b0;
    // Line rate: 2 idle cycles, below FCS + IFG + preamble (24 B = 3 beats) for margin.
    if (line_rate) repeat (2) @(negedge clk);
    else repeat ($urandom_range(2)) @(negedge clk);   // 0 to 2 idle cycles
  endtask

  // Sends a matching frame with the next sequence number and expects its messages.
  task automatic send_good(input bytes_t msgs[$], input int pad);
    foreach (msgs[j]) expect_q.push_back(msgs[j]);
    send_frame(make_frame(16'h0800, 8'h45, 8'd17, PORT, seq_next, 16'(msgs.size()), msgs, pad));
    seq_next += 64'(msgs.size());
  endtask

  // Sends a frame that must be dropped (its messages are not expected).
  task automatic send_bad(input logic [15:0] et, input logic [7:0] ihl, input logic [7:0] proto,
                          input logic [15:0] port);
    bytes_t msgs[$];
    msgs.push_back(rand_msg());
    msgs.push_back(rand_msg());
    send_frame(make_frame(et, ihl, proto, port, 64'hDEAD, 16'd2, msgs, 0));
  endtask

  // Sends a random number of random messages with random padding.
  task automatic send_random_good();
    bytes_t msgs[$];
    int n = $urandom_range(6, 1);
    for (int j = 0; j < n; j++) msgs.push_back(rand_msg());
    send_good(msgs, ($urandom_range(1) == 1) ? int'($urandom_range(13)) : 0);
  endtask

  // Samples the input handshake at each posedge for the driver, and counts overruns.
  always @(posedge clk) begin
    s_hs <= s_tvalid && s_tready;
    if (line_rate && s_tvalid && !s_tready) begin
      overruns <= overruns + 1;
      if (overruns == 0) $display("overrun at t=%0t in frame %0d", $time, frame_no);
    end
  end

  // Drives m_tready: random back-pressure or always ready.
  always @(negedge clk) m_tready <= ready_random ? ($urandom_range(3) != 0) : 1'b1;

  // Collects output beats into messages and compares each finished message.
  always @(posedge clk) begin
    if (!rst && m_tvalid && m_tready) begin
      check(m_tlast || m_tkeep == 8'hFF, "non-last beat with partial tkeep");
      check(m_tkeep != 8'h00 && ((m_tkeep & (m_tkeep + 8'd1)) == 8'h00), "tkeep not contiguous");
      for (int k = 0; k < 8; k++) if (m_tkeep[k]) cur_msg.push_back(m_tdata[8*k +: 8]);
      if (m_tlast) begin
        if (expect_q.size() == 0) begin
          check(1'b0, "unexpected output message");
        end else begin
          check(cur_msg == expect_q[0],
                $sformatf("message %s len %0d mismatch (expected %s len %0d)",
                          cur_msg[0], cur_msg.size(), expect_q[0][0], expect_q[0].size()));
          void'(expect_q.pop_front());
        end
        cur_msg.delete();
      end
    end
  end

  // Counts fault pulses; any before the gap frame is an error.
  always @(posedge clk) begin
    if (!rst && fault_req) begin
      fault_count <= fault_count + 1;
      check(gap_armed, "fault before the gap frame");
      check(fault_code == FC_SEQ_GAP, "fault code is not FC_SEQ_GAP");
    end
  end

  // Cycle-timeout guard.
  always @(posedge clk) begin
    cycles <= cycles + 1;
    if (cycles > MAX_CYCLE) begin
      $display("FAIL tb_udp_mold_parser: timeout after %0d cycles", cycles);
      $fatal(1);
    end
  end

  // Waits until every expected message has come out (bounded).
  task automatic drain();
    int n = 0;
    while (expect_q.size() != 0 && n < 2000) begin
      @(negedge clk);
      n++;
    end
    repeat (20) @(negedge clk);
    check(expect_q.size() == 0, $sformatf("%0d expected messages never came out", expect_q.size()));
  endtask

  // Directed cases: single message, each type alone, mixed packets, padding, heartbeats.
  task automatic directed();
    bytes_t msgs[$];
    msgs.push_back(make_msg("D", 19));
    send_good(msgs, 0);                               // one message, ends on tlast
    msgs.delete();
    msgs.push_back(make_msg("A", 36));
    send_good(msgs, 5);                               // padding after the message
    msgs.delete();
    msgs.push_back(make_msg("D", 19));
    msgs.push_back(make_msg("A", 36));
    msgs.push_back(make_msg("F", 40));
    msgs.push_back(make_msg("E", 31));
    msgs.push_back(make_msg("U", 35));
    send_good(msgs, 0);                               // every alignment
    msgs.delete();
    for (int j = 0; j < 8; j++) msgs.push_back(make_msg("D", 19));
    send_good(msgs, 0);                               // back-to-back D messages
    msgs.delete();
    send_good(msgs, 0);                               // heartbeat, count 0, ends in beat 7
    msgs.push_back(make_msg("E", 31));
    send_good(msgs, 0);                               // sequence continues after heartbeat
    msgs.delete();
    send_frame(make_frame(16'h0800, 8'h45, 8'd17, PORT, seq_next, 16'hFFFF, msgs, 0));
    msgs.push_back(make_msg("U", 35));                // end of session counts as 0 messages
    send_good(msgs, 0);
  endtask

  // Dropped frames: wrong EtherType, IHL, protocol and port, between good frames.
  task automatic dropped();
    bytes_t msgs[$];
    send_bad(16'h0806, 8'h45, 8'd17, PORT);
    send_bad(16'h0800, 8'h46, 8'd17, PORT);
    send_bad(16'h0800, 8'h45, 8'd6, PORT);
    send_bad(16'h0800, 8'h45, 8'd17, PORT + 16'd1);
    msgs.push_back(make_msg("F", 40));
    send_good(msgs, 0);
  endtask

  // Line rate with m_tready high: 60 frames of 1..20 messages (alternately D/A/F/E/U and the
  // short S/D/X/H) at minimum IFG, plus worst cases; no beat may meet s_tready low.
  task automatic line_rate_test();
    bytes_t msgs[$];
    line_rate    = 1'b1;
    ready_random = 1'b0;
    for (int f = 0; f < 60; f++) begin
      msgs.delete();
      for (int j = int'($urandom_range(20, 1)); j > 0; j--) begin
        msgs.push_back((f[0] == 1'b1) ? rand_short_msg() : rand_msg());
      end
      send_good(msgs, 0);
    end
    msgs.delete();
    for (int j = 0; j < 20; j++) msgs.push_back(make_msg("D", 19));
    send_good(msgs, 0);
    send_good(msgs, 0);
    msgs.delete();
    for (int j = 0; j < 20; j++) msgs.push_back(make_msg("H", 25));
    send_good(msgs, 0);                    // 20 H (5 B backlog each) after a quiet line
    repeat (20) @(negedge clk);
    msgs.delete();
    // Back-to-back 12 H frames: the most H that drain within the next frame's header
    // (14 overrun at minimum IFG).
    for (int j = 0; j < 12; j++) msgs.push_back(make_msg("H", 25));
    send_good(msgs, 0);
    send_good(msgs, 0);
    drain();
    check(overruns == 0, $sformatf("%0d beats overran at line rate", overruns));
    line_rate    = 1'b0;
    ready_random = 1'b1;
  endtask

  // Sends a packet whose sequence number skips ahead and expects one FC_SEQ_GAP.
  task automatic gap();
    bytes_t msgs[$];
    msgs.push_back(make_msg("D", 19));
    seq_next += 64'd5;
    gap_armed = 1'b1;
    send_good(msgs, 0);   // our choice: the gap packet's messages are still forwarded
    drain();
    check(fault_count == 1, $sformatf("expected 1 fault, saw %0d", fault_count));
  endtask

  initial begin
    clk = 1'b0;
    repeat (4) @(negedge clk);
    rst = 1'b0;
    @(negedge clk);
    ready_random = 1'b0;
    directed();
    drain();
    ready_random = 1'b1;
    directed();
    dropped();
    for (int j = 0; j < 60; j++) send_random_good();
    drain();
    line_rate_test();
    check(fault_count == 0, "fault during in-sequence traffic");
    gap();
    if (fails == 0) begin
      $display("PASS tb_udp_mold_parser: %0d checks", checks);
    end else begin
      $display("FAIL tb_udp_mold_parser: %0d of %0d checks failed", fails, checks);
      $fatal(1);
    end
    $finish;
  end

endmodule
