`timescale 1ns / 1ps
/*
 * sfp2_tx: builds the FPGA's frames for SFP 2 (protocol: docs/protocol.md) and writes them,
 * already XGMII-encoded, into the clock-crossing FIFO of sfp2_tx_cdc.
 *
 *   OUCH 5.0 (UDP 4000 -> host 4001), one message per datagram, from tracker_core's req:
 *     'O' Enter Order (47 B): UserRefNum = token, Side B/S, Quantity, Symbol = SYMBOL,
 *         Price (8 B, low 32 bits = price), TIF '0' (day), Display 'Y', Capacity 'P',
 *         ISE 'N', CrossType 'N', ClOrdID 14 spaces, no appendage
 *     'X' Cancel Order (11 B): UserRefNum = token, Quantity 0 (cancel all), no appendage
 *   Telemetry (UDP 4002 -> host 4002), 48 B, one per spread-log record plus a heartbeat
 *     every 2^HB_W cycles (about 0.1 s): book, queue position, decision state, position,
 *     fault, counters. Field layout in docs/protocol.md.
 *
 * Nothing is sent until sfp2_rx has learned the host (host_valid). Orders that arrive
 * before that, or with the 4-entry queue full, are dropped and counted (ouch_drops); the
 * decision module then faults on its ack timeout. Telemetry keeps only the newest record:
 * a record that arrives while one is still waiting replaces it (telem_drops counts these).
 * Orders always go before telemetry.
 *
 * Prebuilt frames (low latency): everything in a frame except the per-frame fields is known
 * before the frame is needed, so nothing is computed between a request and its first word:
 *   - the IPv4 header checksum for the next frame of each kind (Enter, Cancel, telemetry) is
 *     kept up to date in registers from the learned host IP and the next IPv4 ID;
 *   - the CRC-32 of the frame's first 8 bytes (host MAC + start of ours) is kept in a register;
 *   - the rest of the CRC runs one word ahead of the words being written out, so the FCS is
 *     ready when the frame's last data word is.
 * In the cycle an order is accepted (straight from req when the queue is empty) the frame is
 * loaded and the /S/ + preamble + SFD word is written; one XGMII word follows every cycle with
 * no gaps (frame bytes, FCS, /T/, idle), which sfp2_tx_cdc relies on to send the frame while
 * it is still being written. The first word carries the frame's word count. A frame is started
 * only while the FIFO is not prog_full, so it always fits. The header registers settle for
 * three cycles after the learned host address changes before a frame may start.
 *
 * Reset: rst_link (power-up only), so a user reset never cuts a frame in half.
 */
module sfp2_tx
  import tracker_pkg::*;
#(
  parameter logic [47:0] FPGA_MAC  = 48'h02_00_00_4B_55_33,
  parameter logic [31:0] FPGA_IP   = 32'hC0A8_0A02,
  parameter logic [63:0] SYMBOL    = "QQQ     ",
  parameter logic [15:0] OUCH_PORT = 16'd4000,
  parameter logic [15:0] HOST_OUCH_PORT = 16'd4001,
  parameter logic [15:0] TELEM_PORT = 16'd4002,
  parameter int          HB_W      = 24
) (
  input  logic        clk,
  input  logic        rst_link,
  // learned host address (sfp2_rx)
  input  logic        host_valid,
  input  logic [47:0] host_mac,
  input  logic [31:0] host_ip,
  // OUCH requests (tracker_core)
  input  order_req_t  req,
  input  logic        req_valid,
  // telemetry sources
  input  log_rec_t    log_rec,
  input  logic        log_valid,
  input  logic        bid_valid,
  input  logic [31:0] bid_price,
  input  logic        ask_valid,
  input  logic [31:0] ask_price,
  input  logic [2:0]  dec_state,
  input  logic [31:0] position,
  input  logic [31:0] last_volume,
  input  logic        fault,
  input  fault_code_e fault_code,
  input  logic        trade_enable,
  input  logic [15:0] rx_bad,
  // to sfp2_tx_cdc
  output logic        fifo_wr_en,
  output logic [76:0] fifo_wr_data,       // {sof, nwords[3:0], xgmii_c[7:0], xgmii_d[63:0]}
  input  logic        fifo_prog_full,
  // counters
  output logic [15:0] ouch_sent,
  output logic [15:0] ouch_drops,
  output logic [15:0] telem_drops
);

  localparam int FB_BYTES = 96;           // largest frame before FCS is 90 bytes
  localparam int HDR      = 42;           // Ethernet 14 + IPv4 20 + UDP 8
  localparam logic [31:0] CRC32_INIT = 32'hFFFF_FFFF;
  localparam logic [31:0] CRC32_POLY = 32'hEDB8_8320;
  localparam logic [63:0] PREAMBLE_SFD = {8'hD5, {6{8'h55}}, 8'hFB};

  /* Advance the reflected IEEE 802.3 CRC-32 across the first nbytes (0..8) bytes of a word. */
  function automatic logic [31:0] crc32_var(input logic [31:0] crc_in, input logic [63:0] d,
                                            input logic [3:0] nbytes);
    logic [31:0] c;
    c = crc_in;
    for (int i = 0; i < 8; i++) begin
      if (4'(i) < nbytes) begin
        for (int j = 0; j < 8; j++) begin
          c = {1'b0, c[31:1]} ^ ({32{c[0] ^ d[8*i + j]}} & CRC32_POLY);
        end
      end
    end
    return c;
  endfunction

  // ===========================================================================
  // Order queue (4 entries) and telemetry snapshot
  // ===========================================================================
  order_req_t  q_mem [4];
  logic [1:0]  q_rd, q_wr;
  logic [2:0]  q_cnt;
  logic        q_pop;
  logic        q_bypass;                // req is sent this cycle without being queued
  logic        q_push;

  assign q_push = req_valid && host_valid && q_cnt != 3'd4 && !q_bypass;

  /* Queue requests that cannot go out at once; count the ones that cannot be queued. */
  always_ff @(posedge clk) begin
    if (rst_link) begin
      q_rd       <= '0;
      q_wr       <= '0;
      q_cnt      <= '0;
      ouch_drops <= '0;
    end else begin
      if (q_push) begin
        q_mem[q_wr] <= req;
        q_wr        <= q_wr + 2'd1;
      end else if (req_valid && !q_bypass) begin
        ouch_drops <= ouch_drops + 16'd1;
      end
      if (q_pop) q_rd <= q_rd + 2'd1;
      q_cnt <= q_cnt + {2'd0, q_push} - {2'd0, q_pop};
    end
  end

  logic [HB_W-1:0] hb_cnt;
  logic            t_pend, t_take, t_hb;
  log_rec_t        t_log;               // newest spread-log record
  logic [31:0]     t_seq;

  /* Keep the newest log record and raise a heartbeat request every 2^HB_W cycles. */
  always_ff @(posedge clk) begin
    if (rst_link) begin
      hb_cnt      <= '0;
      t_pend      <= 1'b0;
      t_hb        <= 1'b0;
      t_log       <= '0;
      telem_drops <= '0;
    end else begin
      hb_cnt <= hb_cnt + 1'b1;
      if (t_take) t_pend <= 1'b0;
      if (log_valid) begin
        t_log  <= log_rec;
        t_hb   <= 1'b0;
        t_pend <= 1'b1;
        if (t_pend && !t_take) telem_drops <= telem_drops + 16'd1;
      end else if (&hb_cnt && !t_pend) begin
        t_hb   <= 1'b1;
        t_pend <= 1'b1;
      end
    end
  end

  // ===========================================================================
  // Prebuilt header parts: IPv4 checksums for the next frame and the first word's CRC
  // ===========================================================================
  localparam logic [15:0] IPLEN_ENTER  = 16'd28 + 16'd47;
  localparam logic [15:0] IPLEN_CANCEL = 16'd28 + 16'd11;
  localparam logic [15:0] IPLEN_TELEM  = 16'd28 + 16'd48;

  logic [15:0] ip_id;                   // IPv4 ID of the next frame
  logic [19:0] csum_base;               // header words that change only with the host IP
  logic [15:0] csum_enter, csum_cancel, csum_telem;   // ready-to-insert checksums
  logic [31:0] crc_w0;                  // CRC-32 state after frame bytes 0..7
  logic [79:0] host_key_d;              // host MAC + IP one cycle ago
  logic [1:0]  settle;                  // cycles since the host address last changed (max 3)
  logic        hdr_ok;

  /* Fold a 20-bit one's-complement sum to 16 bits and invert it: the IPv4 header checksum. */
  function automatic logic [15:0] csum_fold(input logic [19:0] s);
    logic [16:0] f1;
    logic [15:0] f2;
    f1 = {1'b0, s[15:0]} + {13'd0, s[19:16]};
    f2 = f1[15:0] + {15'd0, f1[16]};
    return ~f2;
  endfunction

  /* Keep the header checksums and the first word's CRC current, and track when they are. */
  always_ff @(posedge clk) begin
    logic [63:0] w0;
    if (rst_link) begin
      csum_base   <= '0;
      csum_enter  <= '0;
      csum_cancel <= '0;
      csum_telem  <= '0;
      crc_w0      <= CRC32_INIT;
      host_key_d  <= '0;
      settle      <= '0;
    end else begin
      // 0x4500 + 0x4000 + 0x4011 + our IP + host IP; length and ID are added below
      csum_base   <= 20'h0_4500 + 20'h0_4000 + 20'h0_4011 +
                     {4'd0, FPGA_IP[31:16]} + {4'd0, FPGA_IP[15:0]} +
                     {4'd0, host_ip[31:16]} + {4'd0, host_ip[15:0]};
      csum_enter  <= csum_fold(csum_base + {4'd0, IPLEN_ENTER} + {4'd0, ip_id});
      csum_cancel <= csum_fold(csum_base + {4'd0, IPLEN_CANCEL} + {4'd0, ip_id});
      csum_telem  <= csum_fold(csum_base + {4'd0, IPLEN_TELEM} + {4'd0, ip_id});
      for (int i = 0; i < 6; i++) w0[8*i +: 8] = host_mac[8*(5 - i) +: 8];
      w0[48 +: 8] = FPGA_MAC[47:40];
      w0[56 +: 8] = FPGA_MAC[39:32];
      crc_w0      <= crc32_var(CRC32_INIT, w0, 4'd8);
      host_key_d  <= {host_mac, host_ip};
      if ({host_mac, host_ip} != host_key_d) settle <= '0;
      else if (settle != 2'd3)               settle <= settle + 2'd1;
    end
  end

  assign hdr_ok = (settle == 2'd3);

  // ===========================================================================
  // Frame builder
  // ===========================================================================
  typedef enum logic {S_IDLE, S_EMIT} state_e;
  state_e state;

  logic [FB_BYTES*8-1:0] fb;            // frame bytes, byte b at fb[8*b +: 8]
  logic [6:0]            flen;          // frame length before FCS (>= 60)
  logic [3:0]            nwords;        // XGMII words incl. the preamble word
  logic [3:0]            k;             // XGMII word being written (0 = preamble)
  logic [31:0]           crc;           // CRC-32 state after fb words 0..k-1

  /* Put a big-endian value into fb at byte offset off. */
  function automatic logic [FB_BYTES*8-1:0] put16(input logic [FB_BYTES*8-1:0] f, input int off,
                                                  input logic [15:0] v);
    logic [FB_BYTES*8-1:0] r;
    r = f;
    r[8*off +: 8]       = v[15:8];
    r[8*(off + 1) +: 8] = v[7:0];
    return r;
  endfunction
  function automatic logic [FB_BYTES*8-1:0] put32(input logic [FB_BYTES*8-1:0] f, input int off,
                                                  input logic [31:0] v);
    return put16(put16(f, off, v[31:16]), off + 2, v[15:0]);
  endfunction

  /* Build the whole frame (header with its checksum, payload, zero padding) for one source. */
  function automatic logic [FB_BYTES*8-1:0] build(
      input logic is_ouch, input order_req_t r, input logic [15:0] id,
      input logic [47:0] dmac, input logic [31:0] dip, input logic [6:0] plen,
      input logic [15:0] ipcsum, input logic [48*8-1:0] tpay);
    logic [FB_BYTES*8-1:0] f;
    f = '0;
    for (int i = 0; i < 6; i++) begin
      f[8*i +: 8]       = dmac[8*(5 - i) +: 8];
      f[8*(6 + i) +: 8] = FPGA_MAC[8*(5 - i) +: 8];
    end
    f = put16(f, 12, 16'h0800);
    f = put16(f, 14, 16'h4500);
    f = put16(f, 16, 16'd28 + {9'd0, plen});        // IPv4 total length
    f = put16(f, 18, id);
    f = put16(f, 20, 16'h4000);                     // don't fragment
    f = put16(f, 22, 16'h4011);                     // TTL 64, UDP
    f = put16(f, 24, ipcsum);
    f = put32(f, 26, FPGA_IP);
    f = put32(f, 30, dip);
    f = put16(f, 34, is_ouch ? OUCH_PORT : TELEM_PORT);
    f = put16(f, 36, is_ouch ? HOST_OUCH_PORT : TELEM_PORT);
    f = put16(f, 38, 16'd8 + {9'd0, plen});         // UDP length; UDP checksum 0 (unused)
    if (is_ouch && !r.is_cancel) begin
      f[8*HDR +: 8] = "O";
      f = put32(f, HDR + 1, r.token);
      f[8*(HDR + 5) +: 8] = r.side ? "B" : "S";
      f = put32(f, HDR + 6, r.shares);
      for (int i = 0; i < 8; i++) f[8*(HDR + 10 + i) +: 8] = SYMBOL[8*(7 - i) +: 8];
      f = put32(f, HDR + 22, r.price);              // Price: bytes 18..21 stay 0
      f[8*(HDR + 26) +: 8] = "0";
      f[8*(HDR + 27) +: 8] = "Y";
      f[8*(HDR + 28) +: 8] = "P";
      f[8*(HDR + 29) +: 8] = "N";
      f[8*(HDR + 30) +: 8] = "N";
      for (int i = 0; i < 14; i++) f[8*(HDR + 31 + i) +: 8] = " ";
    end else if (is_ouch) begin
      f[8*HDR +: 8] = "X";
      f = put32(f, HDR + 1, r.token);               // Quantity 0 = cancel all; appendage 0
    end else begin
      f[8*HDR +: 48*8] = tpay;
    end
    return f;
  endfunction

  logic [48*8-1:0] tpay;
  logic [7:0]      tflags;

  assign tflags = {2'b00, t_hb, trade_enable, fault, ask_valid, bid_valid, t_log.both_sides};

  /* Telemetry payload, byte i at tpay[8*i +: 8] (big-endian fields). */
  always_comb begin
    tpay = '0;
    tpay[0 +: 8]  = "T";
    tpay[8 +: 8]  = 8'd1;
    for (int i = 0; i < 4; i++) begin
      tpay[8*(2 + i) +: 8]  = t_seq[8*(3 - i) +: 8];
      tpay[8*(16 + i) +: 8] = bid_price[8*(3 - i) +: 8];
      tpay[8*(20 + i) +: 8] = ask_price[8*(3 - i) +: 8];
      tpay[8*(24 + i) +: 8] = t_log.spread[8*(3 - i) +: 8];
      tpay[8*(28 + i) +: 8] = t_log.shares_before[8*(3 - i) +: 8];
      tpay[8*(32 + i) +: 8] = t_log.shares_after[8*(3 - i) +: 8];
      tpay[8*(36 + i) +: 8] = position[8*(3 - i) +: 8];
      tpay[8*(40 + i) +: 8] = last_volume[8*(3 - i) +: 8];
    end
    for (int i = 0; i < 6; i++) tpay[8*(6 + i) +: 8] = t_log.ts[8*(5 - i) +: 8];
    tpay[8*12 +: 8] = tflags;
    tpay[8*13 +: 8] = {4'd0, fault_code};
    tpay[8*14 +: 8] = {5'd0, dec_state};
    tpay[8*44 +: 8] = telem_drops[15:8];
    tpay[8*45 +: 8] = telem_drops[7:0];
    tpay[8*46 +: 8] = rx_bad[15:8];
    tpay[8*47 +: 8] = rx_bad[7:0];
  end

  logic       start_ouch, start_telem, can_start;
  logic [6:0] plen_ouch;
  order_req_t o_req;                    // the order to send: queue head, or req itself

  // An order goes straight from req when the queue is empty (no queue cycle).
  assign o_req       = (q_cnt != 3'd0) ? q_mem[q_rd] : req;
  assign plen_ouch   = o_req.is_cancel ? 7'd11 : 7'd47;
  assign can_start   = (state == S_IDLE) && !fifo_prog_full && host_valid && hdr_ok;
  assign start_ouch  = can_start && (q_cnt != 3'd0 || req_valid);
  assign start_telem = can_start && q_cnt == 3'd0 && !req_valid && t_pend;
  assign q_bypass    = start_ouch && q_cnt == 3'd0;
  assign q_pop       = start_ouch && q_cnt != 3'd0;
  assign t_take      = start_telem;

  // Emit-pass lanes: wire byte p = 8*(k-1) + i of the frame (k >= 1).
  logic [63:0] emit_d;
  logic [7:0]  emit_c;
  logic [31:0] fcs;
  logic [7:0]  p_base;

  logic [3:0]  km1;                     // fb word shown by emit word k

  assign fcs    = ~crc;
  assign km1    = k - 4'd1;
  assign p_base = {1'b0, km1, 3'b000};

  /* XGMII word k of the frame: preamble, data, FCS, /T/, then idle. */
  always_comb begin
    logic [7:0] p;
    logic [7:0] fl;
    fl = {1'b0, flen};
    for (int i = 0; i < 8; i++) begin
      p = p_base + 8'(i);
      if (k == 4'd0) begin
        emit_d[8*i +: 8] = PREAMBLE_SFD[8*i +: 8];
        emit_c[i]        = (i == 0);
      end else if (p < fl) begin
        emit_d[8*i +: 8] = fb[64*km1 + 8*i +: 8];
        emit_c[i]        = 1'b0;
      end else if (p < fl + 8'd4) begin
        emit_d[8*i +: 8] = fcs[8*(p - fl) +: 8];
        emit_c[i]        = 1'b0;
      end else if (p == fl + 8'd4) begin
        emit_d[8*i +: 8] = 8'hFD;
        emit_c[i]        = 1'b1;
      end else begin
        emit_d[8*i +: 8] = 8'h07;
        emit_c[i]        = 1'b1;
      end
    end
  end

  logic [6:0] crc_left;                 // frame bytes after fb word k-1 not yet in the CRC
  logic [3:0] crc_word;                 // fb word that goes into the CRC this cycle (= k)

  assign crc_word = (k > 4'd11) ? 4'd11 : k;   // fb holds words 0..11

  /* Start a prebuilt frame (preamble word at once), then one word per cycle, CRC one ahead. */
  always_ff @(posedge clk) begin
    if (rst_link) begin
      state        <= S_IDLE;
      fb           <= '0;
      flen         <= '0;
      nwords       <= '0;
      k            <= '0;
      crc          <= CRC32_INIT;
      ip_id        <= '0;
      t_seq        <= '0;
      crc_left     <= '0;
      fifo_wr_en   <= 1'b0;
      fifo_wr_data <= '0;
      ouch_sent    <= '0;
    end else begin
      fifo_wr_en <= 1'b0;
      case (state)
        S_IDLE: begin
          if (start_ouch || start_telem) begin
            logic [6:0]  plen, fl;
            logic [3:0]  nw;
            logic [15:0] cs;
            plen = start_ouch ? plen_ouch : 7'd48;
            fl   = (7'(HDR) + plen < 7'd60) ? 7'd60 : 7'(HDR) + plen;
            // preamble word + ceil((flen + 4 FCS + 1 /T/) / 8) words
            nw   = 4'd1 + 4'((8'(fl) + 8'd12) >> 3);
            cs   = !start_ouch ? csum_telem : (o_req.is_cancel ? csum_cancel : csum_enter);
            fb       <= build(start_ouch, o_req, ip_id, host_mac, host_ip, plen, cs, tpay);
            flen     <= fl;
            nwords   <= nw;
            crc      <= crc_w0;          // bytes 0..7 depend only on the two MAC addresses
            crc_left <= fl - 7'd8;
            k        <= 4'd1;
            fifo_wr_en   <= 1'b1;
            fifo_wr_data <= {1'b1, nw, 8'h01, PREAMBLE_SFD};
            ip_id    <= ip_id + 16'd1;
            if (start_telem) t_seq <= t_seq + 32'd1;
            if (start_ouch) ouch_sent <= ouch_sent + 16'd1;
            state    <= S_EMIT;
          end
        end
        S_EMIT: begin
          // word k shows fb word k-1 and, at the end, ~crc; crc takes in fb word k meanwhile
          fifo_wr_en   <= 1'b1;
          fifo_wr_data <= {1'b0, nwords, emit_c, emit_d};
          if (crc_left != 7'd0) begin
            crc      <= crc32_var(crc, fb[64*crc_word +: 64],
                                  (crc_left >= 7'd8) ? 4'd8 : crc_left[3:0]);
            crc_left <= (crc_left >= 7'd8) ? crc_left - 7'd8 : 7'd0;
          end
          k <= k + 4'd1;
          if (k == nwords - 4'd1) state <= S_IDLE;
        end
        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
