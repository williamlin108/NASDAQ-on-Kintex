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
 * Pre-filter (input side): the input side walks the [length][message] records as they arrive
 * and pushes into the queue only the messages itch_parser would keep, so a whole-market feed
 * does not fill the queue with other stocks. A record is classified once its first 5 bytes
 * (length, type, stock locate) are in:
 *   - before our locate is known: keep S and R (the R for SYMBOL teaches the locate);
 *   - afterwards: keep S and every message with our locate; other stocks are dropped.
 * Our locate is learnt here from the first R whose symbol equals SYMBOL, the same rule as
 * itch_parser, so the two always agree (itch_parser still filters as a second check).
 * The decision is registered and applied the next cycle: the record's bytes are pushed
 * provisionally and taken back out of the queue (cnt moved back to rec_start) if it is
 * dropped. The output side does not start a record while it is undecided, which costs at
 * most one cycle when the record's 5 header bytes straddle two beats. A record length below
 * 12 (no ITCH message is that short) turns the filter off for the rest of the packet.
 * Bytes after the packet's last record (Ethernet padding) are not pushed.
 *
 * Throughput limit: a re-aligned message of L bytes needs ceil(L/8) output beats but brings
 * only (L+2)/8 input beats, so dense frames of short messages for our stock build a backlog
 * in the queue (dropped messages cost input beats only, so they let it drain). When the queue
 * is full s_tready drops; eth_rx_mac then reports FC_OVERRUN (the handoff's accepted "no
 * input FIFO" limit). QSIZE sets how much backlog is absorbed.
 *
 * Sequence check: the first matching packet after rst sets the expected number; afterwards
 * seq != expected raises FC_SEQ_GAP; expected = seq + count (heartbeats, count 0, too).
 */

module udp_mold_parser
  import tracker_pkg::*;
#(
  parameter logic [15:0] UDP_PORT = 16'd12345,
  parameter logic [63:0] SYMBOL   = "AAPL    "   // 8 ASCII chars, space padded (= itch_parser)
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

  // Pre-filter: record walker on the input side (see the header)
  typedef enum logic [1:0] {
    ST_UNDEC,   // header not classified yet: bytes are pushed provisionally
    ST_KEEP,
    ST_DROP
  } rec_st_e;

  localparam int MIN_LEN = 12;           // shortest ITCH 5.0 message (S)

  logic               w_on;          // walking this packet's records
  logic [2:0]         w_hcnt;        // header bytes of the current record seen (0..5)
  logic [7:0]         w_hdr [5];     // len hi, len lo, type, locate hi, locate lo
  logic [15:0]        w_left;        // bytes of the current record still to come (w_hcnt >= 2)
  logic [5:0]         w_roff;        // bytes of the current record seen, saturates at 32
  logic [15:0]        w_started;     // records of this packet started so far
  logic [15:0]        w_count;       // records in this packet
  rec_st_e            w_st;          // status of the current record
  logic [CNT_W-1:0]   rec_start;     // queue position of the current record's first byte
  logic               dec_v, dec_keep;  // a decision for the current record, applied now
  logic [7:0]         sym_buf [8];   // R symbol bytes (record offsets 13..20)
  logic               sym_chk;       // the current R's symbol is complete: compare it now
  logic [15:0]        sym_loc;       // that R's locate
  logic [15:0]        pf_locate;     // our stock locate, learnt from the R for SYMBOL
  logic               pf_valid;

  // Pre-filter: per-beat combinational results
  logic [3:0]         nv;            // valid bytes in the beat
  logic [3:0]         s_a;           // beat bytes that belong to the current record
  logic               new_start;     // a new record starts at byte s_a of this beat
  logic [3:0]         nb;            // bytes of the new record in this beat (nv - s_a)
  rec_st_e            st_eff;        // current record status after applying dec_v
  logic               retract;       // drop the current record's provisional bytes now
  logic               drop_done;     // a record was dropped (counts as finished)
  logic               push_a, push_b;
  logic [3:0]         lo, hi;        // beat bytes [lo, hi) go into the queue
  logic [CNT_W-1:0]   xbase;         // queue position the push continues from (before pops)
  logic [CNT_W-1:0]   base;          // xbase after this cycle's pops
  logic               hold_head;     // the queue head is a record that is still undecided
  logic [7:0]         hdr_c [5];     // current record header with this beat's bytes
  logic [7:0]         hdr_n [5];     // new record header bytes in this beat
  logic               cur_hdr_done, new_hdr_done, bad_len;
  logic [15:0]        len_c, len_n;
  logic               cls_keep;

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
  // Pre-filter
  // ---------------------------------------------------------------------------

  // Says whether a record with this type and stock locate goes into the queue.
  function automatic logic classify(input logic [7:0] t, input logic [15:0] loc,
                                    input logic lock, input logic [15:0] ours);
    if (t == "S") return 1'b1;
    if (!lock)    return t == "R";
    return loc == ours;
  endfunction

  assign nv        = 4'(keep_count(s_tkeep));
  assign st_eff    = dec_v ? (dec_keep ? ST_KEEP : ST_DROP) : w_st;
  assign retract   = dec_v && !dec_keep && out_active;
  assign drop_done = retract;

  // Splits the beat into the current record's bytes [0, s_a) and a new record's [s_a, nv).
  always_comb begin
    if (!w_on || w_hcnt < 3'd2)    s_a = nv;   // filter off, or length still straddling
    else if (w_left < 16'(nv))     s_a = w_left[3:0];
    else                           s_a = nv;
  end
  assign new_start = w_on && (s_a < nv) && (w_started != w_count);
  assign nb        = nv - s_a;

  // Completes both records' headers (length, type, locate) with this beat's bytes.
  always_comb begin
    for (int j = 0; j < 5; j++) begin
      hdr_c[j] = w_hdr[j];
      if (3'(j) >= w_hcnt && (4'(j) - {1'b0, w_hcnt}) < s_a)
        hdr_c[j] = in_byte(s_tdata, j - int'(w_hcnt));
      hdr_n[j] = (4'(j) < nb) ? in_byte(s_tdata, int'(s_a) + j) : 8'h00;
    end
  end
  assign len_c        = {hdr_c[0], hdr_c[1]};
  assign len_n        = {hdr_n[0], hdr_n[1]};
  assign cur_hdr_done = w_on && !new_start && (w_hcnt < 3'd5) &&
                        ({1'b0, w_hcnt} + s_a >= 4'd5);
  assign new_hdr_done = new_start && (nb >= 4'd5);
  // A length becomes known this beat: the current record's (straddled) or the new one's.
  assign bad_len      = push_fire && ((w_on && !new_start && w_hcnt == 3'd1 && len_c < 16'(MIN_LEN)) ||
                                      (new_start && nb >= 4'd2 && len_n < 16'(MIN_LEN)));
  assign cls_keep     = new_hdr_done ? classify(hdr_n[2], {hdr_n[3], hdr_n[4]}, pf_valid, pf_locate)
                                     : classify(hdr_c[2], {hdr_c[3], hdr_c[4]}, pf_valid, pf_locate);

  // Which bytes go into the queue: the current record unless dropped, a new record
  // provisionally; padding after the last record never.
  assign push_a = !w_on || (st_eff != ST_DROP);
  assign push_b = new_start;
  assign lo     = push_a ? 4'd0 : s_a;
  assign hi     = push_b ? nv : s_a;
  assign xbase  = retract ? rec_start : cnt;
  assign base   = xbase - pop_n;
  // The head record is undecided: the output side waits rather than start it.
  assign hold_head = w_on && (w_st == ST_UNDEC) && (rec_start == '0);

  // Walks the records: header capture, remaining length, decisions, our locate.
  always_ff @(posedge clk) begin
    if (rst) begin
      w_on      <= 1'b0;
      w_st      <= ST_KEEP;
      dec_v     <= 1'b0;
      dec_keep  <= 1'b0;
      sym_chk   <= 1'b0;
      pf_valid  <= 1'b0;
      pf_locate <= '0;
    end else begin
      dec_v     <= 1'b0;
      sym_chk   <= 1'b0;
      w_st      <= st_eff;
      rec_start <= rec_start - pop_n;
      if (sym_chk && !pf_valid &&
          {sym_buf[0], sym_buf[1], sym_buf[2], sym_buf[3],
           sym_buf[4], sym_buf[5], sym_buf[6], sym_buf[7]} == SYMBOL) begin
        pf_valid  <= 1'b1;
        pf_locate <= sym_loc;
      end
      if (hdr_last) begin
        // Header beat 7 carries the first record's length (bytes 6-7), seeded at q[0..1].
        w_count   <= count_eff;
        w_started <= 16'd1;
        w_hdr[0]  <= in_byte(s_tdata, 6);
        w_hdr[1]  <= in_byte(s_tdata, 7);
        w_hcnt    <= 3'd2;
        w_left    <= {in_byte(s_tdata, 6), in_byte(s_tdata, 7)};
        w_roff    <= 6'd2;
        rec_start <= '0;
        if ({in_byte(s_tdata, 6), in_byte(s_tdata, 7)} < 16'(MIN_LEN)) begin
          w_on <= 1'b0;
          w_st <= ST_KEEP;
        end else begin
          w_on <= start_body;
          w_st <= ST_UNDEC;
        end
      end else if (push_fire && w_on) begin
        // R symbol bytes (record offsets 13..20) of the current record
        for (int j = 0; j < 8; j++) begin
          for (int k = 0; k < 8; k++) begin
            if (4'(k) < s_a && int'(w_roff) + k == 13 + j) sym_buf[j] <= in_byte(s_tdata, k);
          end
        end
        if (w_roff <= 6'd20 && 7'(w_roff) + 7'(s_a) > 7'd20 && w_hdr[2] == "R") begin
          sym_chk <= 1'b1;
          sym_loc <= {w_hdr[3], w_hdr[4]};
        end
        if (new_start) begin
          w_started <= w_started + 16'd1;
          for (int j = 0; j < 5; j++) w_hdr[j] <= hdr_n[j];
          w_hcnt    <= (nb >= 4'd5) ? 3'd5 : nb[2:0];
          w_left    <= (nb >= 4'd2) ? len_n + 16'd2 - 16'(nb) : '0;
          w_roff    <= 6'(nb);
          rec_start <= base + CNT_W'(s_a - lo);
          w_st      <= ST_UNDEC;
        end else begin
          for (int j = 0; j < 5; j++) w_hdr[j] <= hdr_c[j];
          w_hcnt <= ({1'b0, w_hcnt} + s_a >= 4'd5) ? 3'd5 : 3'({1'b0, w_hcnt} + s_a);
          if (w_hcnt >= 3'd2) w_left <= w_left - 16'(s_a);
          else                w_left <= len_c + 16'd1 - 16'(nv);   // 1 byte seen before
          w_roff <= (w_roff >= 6'd32) ? w_roff : w_roff + 6'(s_a);
        end
        if (bad_len) begin
          // Our choice: a record too short to be ITCH turns the filter off for this packet.
          w_on <= 1'b0;
          w_st <= ST_KEEP;
        end else if (cur_hdr_done || new_hdr_done) begin
          dec_v    <= 1'b1;
          dec_keep <= cls_keep;
        end
      end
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
  assign can_pop    = out_active && (cnt >= need_bytes) && !hold_head;
  // Our choice: a zero-length message carries nothing, so it is skipped (counted as done).
  assign skip_fire  = can_pop && need_len && (len_head == 16'd0);
  assign m_tvalid   = can_pop && (n_take != 4'd0);
  assign out_fire   = m_tvalid && m_tready;
  assign m_tlast    = (cur_len <= 16'd8);
  assign m_tkeep    = keep_mask(n_take);
  assign m_tdata    = need_len ? {q[9], q[8], q[7], q[6], q[5], q[4], q[3], q[2]}
                               : {q[7], q[6], q[5], q[4], q[3], q[2], q[1], q[0]};

  assign msg_done   = skip_fire || (out_fire && m_tlast);
  // A packet is done when its last record is out or dropped (both can finish in one cycle).
  assign frame_done = (msg_done || drop_done) &&
                      (msgs_left == 16'(msg_done) + 16'(drop_done));
  // Our choice: a frame that ends before its last message is complete is dropped.
  assign truncated  = out_active && (in_state != I_BODY) && (cnt < need_bytes);

  assign pop_n  = out_fire ? need_bytes : (skip_fire ? CNT_W'(2) : '0);
  assign push_n = push_fire ? CNT_W'(hi - lo) : '0;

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
      cnt <= base + push_n;
      if (out_fire) begin
        rem      <= cur_len - 16'(n_take);
        need_len <= m_tlast;
      end
      msgs_left <= msgs_left - 16'(msg_done) - 16'(drop_done);
    end
  end

  // ---------------------------------------------------------------------------
  // Queue
  // ---------------------------------------------------------------------------

  // Computes the next queue contents: shift out the popped bytes, append beat bytes [lo, hi)
  // at base (after a retract, base starts from the dropped record's first byte).
  always_comb begin
    logic [CNT_W:0]   idx;
    for (int i = 0; i < QSIZE; i++) begin
      idx       = (CNT_W + 1)'(i) + {1'b0, pop_n};
      q_next[i] = (idx < (CNT_W + 1)'(QSIZE)) ? q[idx[QIDX_W-1:0]] : 8'h00;
      for (int k = 0; k < 8; k++) begin
        if (push_fire && 4'(k) >= lo && 4'(k) < hi && (int'(base) + k - int'(lo) == i))
          q_next[i] = in_byte(s_tdata, k);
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
