`timescale 1ns / 1ps
/*
 * udp_mold_parser: strips Ethernet, IPv4, UDP and MoldUDP64 headers from a frame stream and
 * emits one ITCH message per tlast, re-aligned so message byte 0 is in m_tdata[7:0].
 *
 * Fixed-offset parse (handoff "Packet stack"; no IP options, fragments or ARP). The header
 * is exactly 64 bytes = beats 0..7:
 *   beat 1: EtherType (bytes 12-13) = 0x0800, IPv4 version/IHL (byte 14) = 0x45
 *   beat 2: IPv4 protocol (byte 23) = 17 (UDP)
 *   beat 4: UDP destination port (bytes 36-37) = UDP_PORT
 *   beat 6/7: MoldUDP64 sequence (bytes 52-59), message count (60-61), first length (62-63)
 * A frame failing any check is dropped silently (consumed to tlast).
 *
 * Two independent sides share one byte queue:
 *   - input side: parses header beats, pushes payload beats into the queue, drops the rest;
 *   - output side: pops [length][message] records, up to 8 message bytes per output beat.
 *     The length is popped in the same cycle as the message's first beat (no bubble).
 * The output side keeps draining a frame's last messages while the input side already takes
 * header beats 0..6 of the next frame; only header beat 7 (which seeds the queue) waits.
 *
 * Throughput limit: a re-aligned message of L bytes needs ceil(L/8) output beats but brings
 * only (L+2)/8 input beats, so dense frames of short messages build a backlog in the queue.
 * When the queue is full s_tready drops; eth_rx_mac then reports FC_OVERRUN (the handoff's
 * accepted "no input FIFO" limit). QSIZE sets how much backlog is absorbed.
 *
 * Sequence check: the first matching packet after rst sets the expected number; afterwards
 * seq != expected raises FC_SEQ_GAP; expected = seq + count (heartbeats, count 0, too).
 */

module udp_mold_parser
  import tracker_pkg::*;
#(
  parameter logic [15:0] UDP_PORT = 16'd12345
) (
  input  logic        clk,
  input  logic        rst,
  // Frame stream from eth_rx_mac
  input  logic [63:0] s_tdata,
  input  logic [7:0]  s_tkeep,
  input  logic        s_tlast,
  input  logic        s_tvalid,
  output logic        s_tready,
  // ITCH message stream: one message per tlast
  output logic [63:0] m_tdata,
  output logic [7:0]  m_tkeep,
  output logic        m_tlast,
  output logic        m_tvalid,
  input  logic        m_tready,
  output logic        fault_req,
  output fault_code_e fault_code
);

  // Our choice: 128 bytes of register queue. Backlog per message (output beats * 8 minus
  // length + 2) is up to 5 B (H) or 3 B (D, U), so 20 short messages need about 100 B
  // (see the throughput note in the header).
  localparam int QSIZE  = 128;
  localparam int QIDX_W = $clog2(QSIZE);
  localparam int CNT_W  = QIDX_W + 1;      // holds 0..QSIZE

  typedef enum logic [1:0] {
    I_HDR,    // consuming header beats 0..7
    I_BODY,   // pushing payload beats into the queue
    I_DROP    // discarding the rest of the frame
  } in_state_e;

  // Input side
  in_state_e          in_state;
  logic [2:0]         beat_idx;     // header beat number (wraps to 0 after beat 7)
  logic               hdr_ok;       // all header checks so far passed
  logic [31:0]        seq_hi;       // sequence bytes 52-55 from beat 6

  // Queue
  logic [7:0]         q [QSIZE];    // byte queue, q[0] is the oldest byte
  logic [7:0]         q_next [QSIZE];
  logic [CNT_W-1:0]   cnt;          // valid bytes in q

  // Output side
  logic               out_active;   // messages of the current packet still to emit
  logic               need_len;     // queue head is a 2-byte message length
  logic [15:0]        rem;          // message bytes still to emit (when !need_len)
  logic [15:0]        msgs_left;    // messages of this packet not yet finished

  // Sequence check pipeline (the 64-bit compare is registered straight into fault_req)
  logic               chk_valid;
  logic [63:0]        seq_r;
  logic [15:0]        count_r;
  logic [63:0]        expected;
  logic               have_expected;

  // Combinational helpers
  logic               s_fire, push_fire, hdr_last, beat_ok, hdr_ok_now, start_body;
  logic [15:0]        mold_count, count_eff, len_head, cur_len;
  logic [3:0]         n_take;       // message bytes in the current output beat (0..8)
  logic [CNT_W-1:0]   off;          // queue offset of the message bytes (2 past a length)
  logic [CNT_W-1:0]   need_bytes;   // queue bytes the next pop consumes
  logic               can_pop, skip_fire, out_fire, msg_done, frame_done, truncated;
  logic [CNT_W-1:0]   pop_n, push_n;

  // Returns byte k of a 64-bit beat.
  function automatic logic [7:0] in_byte(input logic [63:0] d, input int k);
    return d[8*k +: 8];
  endfunction

  // Counts the valid bytes of a beat (tkeep is contiguous from bit 0).
  function automatic logic [CNT_W-1:0] keep_count(input logic [7:0] keep);
    logic [CNT_W-1:0] n;
    n = '0;
    for (int k = 0; k < 8; k++) n = n + CNT_W'(keep[k]);
    return n;
  endfunction

  // Builds a contiguous tkeep with the low n bits set (n = 1..8).
  function automatic logic [7:0] keep_mask(input logic [3:0] n);
    return 8'hFF >> (4'd8 - n);
  endfunction

  assign s_fire    = s_tvalid && s_tready;
  assign push_fire = (in_state == I_BODY) && s_fire;
  assign hdr_last  = (in_state == I_HDR) && s_fire && (beat_idx == 3'd7);

  // ---------------------------------------------------------------------------
  // Input side
  // ---------------------------------------------------------------------------

  // Checks the header fields that live in the current header beat.
  always_comb begin
    unique case (beat_idx)
      3'd1:    beat_ok = (in_byte(s_tdata, 4) == 8'h08) && (in_byte(s_tdata, 5) == 8'h00)
                      && (in_byte(s_tdata, 6) == 8'h45);
      3'd2:    beat_ok = (in_byte(s_tdata, 7) == 8'd17);
      3'd4:    beat_ok = ({in_byte(s_tdata, 4), in_byte(s_tdata, 5)} == UDP_PORT);
      default: beat_ok = 1'b1;
    endcase
  end

  assign hdr_ok_now = ((beat_idx == 3'd0) || hdr_ok) && beat_ok;
  assign mold_count = {in_byte(s_tdata, 4), in_byte(s_tdata, 5)};
  // Our choice: count 0xFFFF (end of session) carries no messages, so it counts as 0.
  assign count_eff  = (mold_count == 16'hFFFF) ? 16'd0 : mold_count;
  assign start_body = hdr_ok_now && (count_eff != 16'd0) && !s_tlast;

  // Header beats 0..6 and dropped beats are always taken; header beat 7 waits until the
  // previous packet's messages are out; payload waits for room for a whole beat.
  always_comb begin
    unique case (in_state)
      I_HDR:   s_tready = !((beat_idx == 3'd7) && out_active);
      I_BODY:  s_tready = (cnt <= CNT_W'(QSIZE - 8));
      default: s_tready = 1'b1;
    endcase
  end

  // Input state machine: header checks, then push or drop the payload up to tlast.
  always_ff @(posedge clk) begin
    if (rst) begin
      in_state <= I_HDR;
      beat_idx <= '0;
      hdr_ok   <= 1'b0;
      seq_hi   <= '0;
    end else begin
      unique case (in_state)
        I_HDR: begin
          if (s_fire) begin
            beat_idx <= s_tlast ? 3'd0 : beat_idx + 3'd1;
            hdr_ok   <= hdr_ok_now;
            if (beat_idx == 3'd6) begin
              seq_hi <= {in_byte(s_tdata, 4), in_byte(s_tdata, 5),
                         in_byte(s_tdata, 6), in_byte(s_tdata, 7)};
            end
            // A frame ending inside the header (a heartbeat ends in beat 7) stays in I_HDR.
            if (hdr_last && !s_tlast) in_state <= start_body ? I_BODY : I_DROP;
          end
        end
        I_BODY: begin
          if (push_fire && s_tlast) in_state <= I_HDR;
          // Bytes after the last message (Ethernet padding) are discarded.
          else if (frame_done)      in_state <= I_DROP;
        end
        I_DROP: begin
          if (s_fire && s_tlast) in_state <= I_HDR;
        end
        default: in_state <= I_HDR;
      endcase
    end
  end

  // ---------------------------------------------------------------------------
  // Output side
  // ---------------------------------------------------------------------------

  // Queue head decode: an optional 2-byte length, then the next output beat's bytes.
  assign len_head   = {q[0], q[1]};
  assign cur_len    = need_len ? len_head : rem;
  assign n_take     = (cur_len >= 16'd8) ? 4'd8 : cur_len[3:0];
  assign off        = need_len ? CNT_W'(2) : '0;
  assign need_bytes = off + CNT_W'(n_take);
  assign can_pop    = out_active && (cnt >= need_bytes);
  // Our choice: a zero-length message carries nothing, so it is skipped (counted as done).
  assign skip_fire  = can_pop && need_len && (len_head == 16'd0);
  assign m_tvalid   = can_pop && (n_take != 4'd0);
  assign out_fire   = m_tvalid && m_tready;
  assign m_tlast    = (cur_len <= 16'd8);
  assign m_tkeep    = keep_mask(n_take);
  assign m_tdata    = need_len ? {q[9], q[8], q[7], q[6], q[5], q[4], q[3], q[2]}
                               : {q[7], q[6], q[5], q[4], q[3], q[2], q[1], q[0]};

  assign msg_done   = skip_fire || (out_fire && m_tlast);
  assign frame_done = msg_done && (msgs_left == 16'd1);
  // Our choice: a frame that ends before its last message is complete is dropped.
  assign truncated  = out_active && (in_state != I_BODY) && (cnt < need_bytes);

  assign pop_n  = out_fire ? need_bytes : (skip_fire ? CNT_W'(2) : '0);
  assign push_n = push_fire ? keep_count(s_tkeep) : '0;

  // Output state machine: walks the packet's [length][message] records.
  always_ff @(posedge clk) begin
    if (rst) begin
      out_active <= 1'b0;
      need_len   <= 1'b0;
      rem        <= '0;
      msgs_left  <= '0;
      cnt        <= '0;
    end else if (hdr_last) begin
      // Beat 7 is only accepted with the output side idle; it seeds the first length.
      out_active <= start_body;
      need_len   <= 1'b1;
      msgs_left  <= count_eff;
      cnt        <= CNT_W'(2);
    end else if (frame_done || truncated) begin
      out_active <= 1'b0;
      cnt        <= '0;
    end else begin
      cnt <= cnt - pop_n + push_n;
      if (out_fire) begin
        rem      <= cur_len - 16'(n_take);
        need_len <= m_tlast;
      end
      if (msg_done) msgs_left <= msgs_left - 16'd1;
    end
  end

  // ---------------------------------------------------------------------------
  // Queue
  // ---------------------------------------------------------------------------

  // Computes the next queue contents: shift out the popped bytes, append the pushed beat.
  always_comb begin
    logic [CNT_W:0]   idx;
    logic [CNT_W-1:0] base;
    base = cnt - pop_n;
    for (int i = 0; i < QSIZE; i++) begin
      idx       = (CNT_W + 1)'(i) + {1'b0, pop_n};
      q_next[i] = (idx < (CNT_W + 1)'(QSIZE)) ? q[idx[QIDX_W-1:0]] : 8'h00;
      for (int k = 0; k < 8; k++) begin
        if (push_fire && (int'(base) + k == i)) q_next[i] = in_byte(s_tdata, k);
      end
    end
  end

  // Holds the queue bytes; header beat 7 seeds it with the first message length.
  always_ff @(posedge clk) begin
    if (hdr_last) begin
      q[0] <= in_byte(s_tdata, 6);
      q[1] <= in_byte(s_tdata, 7);
    end else begin
      q <= q_next;
    end
  end

  // ---------------------------------------------------------------------------
  // Sequence check
  // ---------------------------------------------------------------------------

  // Checks the MoldUDP64 sequence number of each matching packet one cycle after its header.
  always_ff @(posedge clk) begin
    if (rst) begin
      chk_valid     <= 1'b0;
      seq_r         <= '0;
      count_r       <= '0;
      expected      <= '0;
      have_expected <= 1'b0;
      fault_req     <= 1'b0;
    end else begin
      chk_valid <= hdr_last && hdr_ok_now;
      if (hdr_last) begin
        seq_r   <= {seq_hi, in_byte(s_tdata, 0), in_byte(s_tdata, 1),
                    in_byte(s_tdata, 2), in_byte(s_tdata, 3)};
        count_r <= count_eff;
      end
      fault_req <= 1'b0;
      if (chk_valid) begin
        fault_req     <= have_expected && (seq_r != expected);
        expected      <= seq_r + 64'(count_r);
        have_expected <= 1'b1;
      end
    end
  end

  // This module raises only one fault kind, so the code is constant.
  assign fault_code = FC_SEQ_GAP;

endmodule
