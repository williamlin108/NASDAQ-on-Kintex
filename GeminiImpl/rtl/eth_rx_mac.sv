`timescale 1ns / 1ps
/*
 * eth_rx_mac: minimal 10GbE receive MAC, 64-bit XGMII in, 64-bit AXI-Stream frame out.
 *
 * Derived from the RX half of V1/fpga/Trader/Trader.srcs/sources_1/new/eth_xgmii_axis_mac.sv
 * (TX path, tuser and diagnostic pulses dropped). Spec: handoff "MAC" platform choice and
 * the eth_rx_mac module row; ports and timing in docs/interfaces.md.
 *
 *   Stage 1 (aligner): a frame may start (/S/ = 0xFB control) in XGMII lane 0 or lane 4.
 *     Lane-4 frames are shifted by four bytes so every frame starts in lane 0.
 *   Stage 2 (framer): checks /S/ + 6x 0x55 + 0xD5, holds one word back so the 4-byte FCS
 *     can be stripped when /T/ (0xFD) arrives, and runs the IEEE 802.3 CRC-32.
 *
 * Output frames start at the destination MAC; preamble, SFD and FCS are stripped. tkeep is
 * all ones except on the tlast beat, where it is contiguous from bit 0; bytes outside tkeep
 * are zero. There is no frame buffer and no back-pressure: m_tready is only watched for
 * FC_OVERRUN. A bad FCS raises FC_BAD_CRC two cycles after the tlast-carrying word arrived.
 *
 * Wire byte i (0..7) of a word is data[8*i +: 8] with control bit [i].
 */
module eth_rx_mac
  import tracker_pkg::*;
(
  input  logic        clk,
  input  logic        rst,
  input  logic [63:0] xgmii_rxd,
  input  logic [7:0]  xgmii_rxc,
  output logic [63:0] m_tdata,
  output logic [7:0]  m_tkeep,
  output logic        m_tlast,
  output logic        m_tvalid,
  input  logic        m_tready,
  output logic        fault_req,
  output fault_code_e fault_code
);

  localparam logic [7:0]  XGMII_IDLE      = 8'h07;
  localparam logic [7:0]  XGMII_START     = 8'hFB;
  localparam logic [7:0]  XGMII_TERM      = 8'hFD;
  localparam logic [63:0] XGMII_IDLE_WORD = {8{XGMII_IDLE}};
  localparam logic [63:0] PREAMBLE_SFD    = {8'hD5, {6{8'h55}}, XGMII_START};
  localparam logic [31:0] CRC32_INIT      = 32'hFFFF_FFFF;
  localparam logic [31:0] CRC32_POLY      = 32'hEDB8_8320;
  // Running the reflected CRC over payload *and* FCS leaves this constant when the FCS is
  // right, so the FCS bytes never have to be pulled out of the word for the check.
  localparam logic [31:0] CRC32_RESIDUE   = 32'hDEBB_20E3;

  /* Advance the reflected IEEE 802.3 CRC-32 across one wire byte (LSB first). */
  function automatic logic [31:0] crc32_byte(input logic [31:0] crc_in, input logic [7:0] b);
    logic [31:0] c;
    c = crc_in;
    for (int i = 0; i < 8; i++) begin
      c = {1'b0, c[31:1]} ^ ({32{c[0] ^ b[i]}} & CRC32_POLY);
    end
    return c;
  endfunction

  /* Advance the CRC-32 across the first nbytes (0..8) bytes of a word. */
  function automatic logic [31:0] crc32_var(input logic [31:0] crc_in, input logic [63:0] d,
                                            input logic [3:0] nbytes);
    logic [31:0] c;
    c = crc_in;
    for (int i = 0; i < 8; i++) begin
      if (4'(i) < nbytes) c = crc32_byte(c, d[8*i +: 8]);
    end
    return c;
  endfunction

  /* Return a tkeep mask with the low n (0..8) bits set. */
  function automatic logic [7:0] keep_mask(input logic [3:0] n);
    logic [7:0] k;
    for (int i = 0; i < 8; i++) k[i] = (4'(i) < n);
    return k;
  endfunction

  /* Zero the bytes of a word that are outside its tkeep mask. */
  function automatic logic [63:0] mask_data(input logic [63:0] d, input logic [7:0] k);
    logic [63:0] m;
    for (int i = 0; i < 8; i++) m[8*i +: 8] = k[i] ? d[8*i +: 8] : 8'h00;
    return m;
  endfunction

  /* Return the lowest lane whose control bit is set (only meaningful when c != 0). */
  function automatic logic [2:0] first_ctrl_lane(input logic [7:0] c);
    logic [2:0] lane;
    lane = 3'd0;
    for (int i = 7; i >= 0; i--) begin
      if (c[i]) lane = 3'(i);
    end
    return lane;
  endfunction

  // ===========================================================================
  // Stage 1: lane-0 / lane-4 start alignment
  // ===========================================================================
  logic        lane0_start, lane4_start;
  logic        lane4_mode;     // current frame started in lane 4: output = shifted word
  logic [31:0] prev_hi_d;      // upper half of the previous XGMII word
  logic [3:0]  prev_hi_c;
  logic [63:0] aln_next_d;
  logic [7:0]  aln_next_c;
  logic [63:0] aln_d;          // registered aligned word (frame start always in lane 0)
  logic [7:0]  aln_c;
  logic        aln_sfd;        // aln word is exactly /S/ + preamble + SFD
  logic        aln_start;      // aln word has /S/ in lane 0

  assign lane0_start = xgmii_rxc[0] && (xgmii_rxd[7:0]   == XGMII_START);
  assign lane4_start = xgmii_rxc[4] && (xgmii_rxd[39:32] == XGMII_START);

  /* Pick the direct word, or the word shifted by four lanes while in a lane-4 frame. */
  always_comb begin
    // A lane-0 start takes effect in its own cycle. With the 5-byte minimum receive IFG a
    // lane-0 start never shares a shifted word with the previous frame's /T/, so nothing
    // of the previous frame is lost when the mode flips back.
    if (lane4_mode && !lane0_start) begin
      aln_next_d = {xgmii_rxd[31:0], prev_hi_d};
      aln_next_c = {xgmii_rxc[3:0], prev_hi_c};
    end else begin
      aln_next_d = xgmii_rxd;
      aln_next_c = xgmii_rxc;
    end
  end

  /* Remember which lane the latest /S/ was in; a lane-4 /S/ reaches lane 0 one word later. */
  always_ff @(posedge clk) begin
    if (rst) begin
      lane4_mode <= 1'b0;
    end else if (lane0_start) begin
      lane4_mode <= 1'b0;
    end else if (lane4_start) begin
      lane4_mode <= 1'b1;
    end
  end

  /* Register the aligned word and its start/SFD compares for stage 2. */
  always_ff @(posedge clk) begin
    if (rst) begin
      prev_hi_d <= {4{XGMII_IDLE}};
      prev_hi_c <= 4'b1111;
      aln_d     <= XGMII_IDLE_WORD;
      aln_c     <= 8'hFF;
      aln_sfd   <= 1'b0;
      aln_start <= 1'b0;
    end else begin
      prev_hi_d <= xgmii_rxd[63:32];
      prev_hi_c <= xgmii_rxc[7:4];
      aln_d     <= aln_next_d;
      aln_c     <= aln_next_c;
      aln_sfd   <= (aln_next_c == 8'h01) && (aln_next_d == PREAMBLE_SFD);
      aln_start <= aln_next_c[0] && (aln_next_d[7:0] == XGMII_START);
    end
  end

  // ===========================================================================
  // Stage 2: preamble check, one-word FCS hold-back, CRC-32
  // ===========================================================================
  logic        in_frame;       // between SFD and /T/
  logic        have_prev;      // prev_d holds a data word not yet sent
  logic [63:0] prev_d;
  logic [31:0] crc;            // CRC over every frame byte received so far (incl. prev_d)

  logic        pend_valid;     // 1..3 byte tail left over when /T/ is in lanes 5..7
  logic [63:0] pend_d;
  logic [7:0]  pend_k;

  logic        crc_check;      // crc_end is the CRC of a finished frame
  logic [31:0] crc_end;
  logic        frame_err;      // malformed frame (see choices below)

  logic        data_word, end_word, term_ok;
  logic [2:0]  term_lane;
  logic [3:0]  tail_bytes;     // payload bytes left after prev_d when /T/ is in lanes 5..7
  logic [3:0]  last_bytes;     // payload bytes of prev_d when /T/ is in lanes 0..4

  assign data_word  = in_frame && (aln_c == 8'h00);
  assign end_word   = in_frame && (aln_c != 8'h00);
  assign term_lane  = first_ctrl_lane(aln_c);
  assign term_ok    = (aln_d[{term_lane, 3'b000} +: 8] == XGMII_TERM);
  // /T/ in lane t means prev_d plus t bytes remain, of which the last 4 are the FCS.
  assign last_bytes = {1'b0, term_lane} + 4'd4;
  assign tail_bytes = {1'b0, term_lane} - 4'd4;

  /* Track the frame boundaries and accumulate the CRC over every byte after the SFD. */
  always_ff @(posedge clk) begin
    if (rst) begin
      in_frame  <= 1'b0;
      have_prev <= 1'b0;
      prev_d    <= 64'd0;
      crc       <= CRC32_INIT;
    end else if (!in_frame) begin
      if (aln_sfd) begin
        in_frame  <= 1'b1;
        have_prev <= 1'b0;
        crc       <= CRC32_INIT;
      end
    end else if (data_word) begin
      crc       <= crc32_var(crc, aln_d, 4'd8);
      prev_d    <= aln_d;
      have_prev <= 1'b1;
    end else begin
      // Any control character ends the frame; end_word below decides good or bad.
      in_frame  <= 1'b0;
      have_prev <= 1'b0;
    end
  end

  /* Finish the CRC on the /T/ word and flag malformed frames. */
  always_ff @(posedge clk) begin
    if (rst) begin
      crc_check <= 1'b0;
      crc_end   <= CRC32_INIT;
      frame_err <= 1'b0;
    end else begin
      crc_check <= end_word && term_ok && have_prev;
      crc_end   <= crc32_var(crc, aln_d, {1'b0, term_lane});
      // Choice (doc silent): a /S/ without a clean preamble/SFD, a frame shorter than one
      // full word plus /T/, or a control character other than /T/ mid-frame raises
      // FC_BAD_CRC too, since such a frame cannot be trusted any more than a bad FCS.
      frame_err <= (end_word && !(term_ok && have_prev)) ||
                   (!in_frame && aln_start && !aln_sfd);
    end
  end

  /* Emit the held-back word each cycle, stripping the FCS from the last one or two words. */
  always_ff @(posedge clk) begin
    if (rst) begin
      m_tdata    <= 64'd0;
      m_tkeep    <= 8'h00;
      m_tlast    <= 1'b0;
      m_tvalid   <= 1'b0;
      pend_valid <= 1'b0;
      pend_d     <= 64'd0;
      pend_k     <= 8'h00;
    end else begin
      m_tvalid   <= 1'b0;
      m_tlast    <= 1'b0;
      pend_valid <= 1'b0;
      // The tail is sent the cycle after /T/; the next frame's first beat comes at least
      // two cycles later (its /S/ word and its first data word are held), so no clash.
      if (pend_valid) begin
        m_tdata  <= pend_d;
        m_tkeep  <= pend_k;
        m_tlast  <= 1'b1;
        m_tvalid <= 1'b1;
      end
      if (data_word && have_prev) begin
        m_tdata  <= prev_d;
        m_tkeep  <= 8'hFF;
        m_tvalid <= 1'b1;
      end else if (end_word && have_prev) begin
        m_tvalid <= 1'b1;
        if (!term_ok) begin
          // Malformed end: close the frame downstream; frame_err raises the fault.
          m_tdata <= prev_d;
          m_tkeep <= 8'hFF;
          m_tlast <= 1'b1;
        end else if (term_lane <= 3'd4) begin
          m_tdata <= mask_data(prev_d, keep_mask(last_bytes));
          m_tkeep <= keep_mask(last_bytes);
          m_tlast <= 1'b1;
        end else begin
          m_tdata    <= prev_d;
          m_tkeep    <= 8'hFF;
          pend_valid <= 1'b1;
          pend_d     <= mask_data(aln_d, keep_mask(tail_bytes));
          pend_k     <= keep_mask(tail_bytes);
        end
      end
    end
  end

  // ===========================================================================
  // Faults
  // ===========================================================================
  logic crc_bad, overrun;

  assign crc_bad = crc_check && (crc_end != CRC32_RESIDUE);
  assign overrun = m_tvalid && !m_tready;

  /* Pulse fault_req for one cycle per bad frame or per overrun beat. */
  always_ff @(posedge clk) begin
    if (rst) begin
      fault_req  <= 1'b0;
      fault_code <= FC_NONE;
    end else begin
      fault_req <= crc_bad || frame_err || overrun;
      // Choice (doc silent): if both happen in one cycle, report the CRC fault.
      if (crc_bad || frame_err) begin
        fault_code <= FC_BAD_CRC;
      end else if (overrun) begin
        fault_code <= FC_OVERRUN;
      end else begin
        fault_code <= FC_NONE;
      end
    end
  end

endmodule
