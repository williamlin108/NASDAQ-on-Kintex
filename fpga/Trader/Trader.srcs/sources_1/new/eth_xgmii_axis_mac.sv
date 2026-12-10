`timescale 1ns / 1ps
/*
 * Low-latency 10GbE 64-bit XGMII <-> 64-bit AXI-Stream Ethernet MAC.
 *
 * Features:
 *   - Cut-through TX (1-cycle latency from s_axis_tx_tvalid to XGMII_START):
 *     prepends 7B preamble + SFD ({0xD5, 6{0x55}, 0xFB}), zero-pads frames
 *     shorter than 60 bytes before FCS, appends parallel 64-bit IEEE 802.3
 *     CRC-32 FCS, and enforces >= 12-byte Inter-Frame Gap (IFG).
 *   - Cut-through RX (2-cycle latency): normalizes both Lane-0 and Lane-4
 *     IEEE 802.3 Clause 46 XGMII start alignments, strips preamble/SFD and
 *     4-byte FCS, and validates parallel IEEE 802.3 CRC-32 on the final beat.
 *   - Independent rx_clk and tx_clk domains so GTY multi-channel PCS/PMA
 *     wrappers can run RX on a shared core clock and TX on per-lane tx_mii_clk.
 *
 * AXI-Stream / XGMII byte-lane convention:
 *   Wire byte i (0..7) is data[8*i +: 8] with control/keep bit [i].
 */

module eth_xgmii_axis_mac (
  input  logic        rx_clk,
  input  logic        rx_rst_n,
  input  logic        tx_clk,
  input  logic        tx_rst_n,

  // 64-bit XGMII RX (from 10GBASE-R PCS)
  input  logic [63:0] xgmii_rxd,
  input  logic [7:0]  xgmii_rxc,

  // 64-bit XGMII TX (to 10GBASE-R PCS)
  output logic [63:0] xgmii_txd,
  output logic [7:0]  xgmii_txc,

  // 64-bit AXI-Stream RX output (FCS stripped; tuser=1 on tlast if bad FCS/frame)
  output logic [63:0] m_axis_rx_tdata,
  output logic [7:0]  m_axis_rx_tkeep,
  output logic        m_axis_rx_tvalid,
  output logic        m_axis_rx_tlast,
  output logic        m_axis_rx_tuser,

  // 64-bit AXI-Stream TX input (padded to >=60B before FCS; continuous tvalid per frame)
  input  logic [63:0] s_axis_tx_tdata,
  input  logic [7:0]  s_axis_tx_tkeep,
  input  logic        s_axis_tx_tvalid,
  input  logic        s_axis_tx_tlast,
  output logic        s_axis_tx_tready,

  // Diagnostic pulses (rx_clk domain)
  output logic        rx_good_frame_o,
  output logic        rx_crc_error_o
);

  localparam logic [7:0]  XGMII_IDLE  = 8'h07;
  localparam logic [7:0]  XGMII_START = 8'hFB;
  localparam logic [7:0]  XGMII_TERM  = 8'hFD;
  localparam logic [63:0] XGMII_IDLE_WORD = {8{XGMII_IDLE}};
  localparam logic [63:0] XGMII_PREAMBLE_SFD = {
    8'hD5, 8'h55, 8'h55, 8'h55, 8'h55, 8'h55, 8'h55, XGMII_START
  };
  localparam logic [31:0] CRC32_INIT = 32'hFFFF_FFFF;
  localparam logic [31:0] CRC32_POLY = 32'hEDB8_8320;

  /* Advance reflected IEEE 802.3 CRC-32 across one wire byte (LSB first). */
  function automatic logic [31:0] crc32_byte(
    input logic [31:0] crc_in,
    input logic [7:0]  b
  );
    logic [31:0] c;
    c = crc_in;
    for (int i = 0; i < 8; i++) begin
      c = {1'b0, c[31:1]} ^ ({32{c[0] ^ b[i]}} & CRC32_POLY);
    end
    return c;
  endfunction

  /* Advance IEEE 802.3 CRC-32 across 1..8 contiguous bytes of a 64-bit word. */
  function automatic logic [31:0] crc32_var(
    input logic [31:0] crc_in,
    input logic [63:0] d,
    input logic [3:0]  nbytes
  );
    logic [31:0] c1, c2, c3, c4, c5, c6, c7, c8;
    c1 = crc32_byte(crc_in, d[7:0]);
    c2 = crc32_byte(c1,     d[15:8]);
    c3 = crc32_byte(c2,     d[23:16]);
    c4 = crc32_byte(c3,     d[31:24]);
    c5 = crc32_byte(c4,     d[39:32]);
    c6 = crc32_byte(c5,     d[47:40]);
    c7 = crc32_byte(c6,     d[55:48]);
    c8 = crc32_byte(c7,     d[63:56]);
    unique case (nbytes)
      4'd0:    return crc_in;
      4'd1:    return c1;
      4'd2:    return c2;
      4'd3:    return c3;
      4'd4:    return c4;
      4'd5:    return c5;
      4'd6:    return c6;
      4'd7:    return c7;
      default: return c8;
    endcase
  endfunction

  /* Mask disabled AXI-Stream byte lanes to zero so zero-padding is automatic. */
  function automatic logic [63:0] mask_keep(
    input logic [63:0] d,
    input logic [7:0]  k
  );
    logic [63:0] m;
    for (int i = 0; i < 8; i++) begin
      m[8*i +: 8] = k[i] ? d[8*i +: 8] : 8'h00;
    end
    return m;
  endfunction

  /* Count valid bytes in an AXI-Stream tkeep mask. */
  function automatic logic [3:0] count_keep(input logic [7:0] k);
    logic [3:0] cnt;
    cnt = 4'd0;
    for (int i = 0; i < 8; i++) begin
      cnt = cnt + {3'd0, k[i]};
    end
    return cnt;
  endfunction

  // ===========================================================================
  // TX Datapath (tx_clk domain)
  // ===========================================================================
  typedef enum logic [1:0] {
    TX_IDLE   = 2'd0,
    TX_ACTIVE = 2'd1,
    TX_TAIL   = 2'd2,
    TX_IFG    = 2'd3
  } tx_state_e;

  tx_state_e   tx_state;
  logic [63:0] tx_hold_data;
  logic [3:0]  tx_hold_len;
  logic        tx_hold_last;
  logic [15:0] tx_bytes_sent;
  logic [31:0] tx_crc;
  logic [63:0] tx_tail_d;
  logic [7:0]  tx_tail_c;
  logic        tx_tail_ifg;

  logic [15:0] tx_unpadded_end;
  logic [15:0] tx_rem_bytes_full;
  logic [3:0]  tx_rem_bytes_last;
  logic [31:0] tx_fcs_comb;

  assign tx_unpadded_end   = tx_bytes_sent + {12'd0, tx_hold_len};
  assign tx_rem_bytes_full = (tx_unpadded_end < 16'd60)
                             ? (16'd60 - tx_bytes_sent)
                             : {12'd0, tx_hold_len};
  assign tx_rem_bytes_last = tx_rem_bytes_full[3:0];
  assign tx_fcs_comb       = ~crc32_var(tx_crc, tx_hold_data, tx_rem_bytes_last);

  assign s_axis_tx_tready = (tx_state == TX_IDLE) ||
                            ((tx_state == TX_ACTIVE) && !tx_hold_last);

  always_ff @(posedge tx_clk) begin
    if (!tx_rst_n) begin
      tx_state      <= TX_IDLE;
      xgmii_txd     <= XGMII_IDLE_WORD;
      xgmii_txc     <= 8'hFF;
      tx_hold_data  <= 64'd0;
      tx_hold_len   <= 4'd0;
      tx_hold_last  <= 1'b0;
      tx_bytes_sent <= 16'd0;
      tx_crc        <= CRC32_INIT;
      tx_tail_d     <= XGMII_IDLE_WORD;
      tx_tail_c     <= 8'hFF;
      tx_tail_ifg   <= 1'b0;
    end else begin
      unique case (tx_state)
        TX_IDLE: begin
          if (s_axis_tx_tvalid) begin
            xgmii_txd     <= XGMII_PREAMBLE_SFD;
            xgmii_txc     <= 8'h01;
            tx_hold_data  <= mask_keep(s_axis_tx_tdata, s_axis_tx_tkeep);
            tx_hold_len   <= count_keep(s_axis_tx_tkeep);
            tx_hold_last  <= s_axis_tx_tlast;
            tx_bytes_sent <= 16'd0;
            tx_crc        <= CRC32_INIT;
            tx_state      <= TX_ACTIVE;
          end else begin
            xgmii_txd <= XGMII_IDLE_WORD;
            xgmii_txc <= 8'hFF;
          end
        end

        TX_ACTIVE: begin
          if (!tx_hold_last) begin
            // Full 8-byte intermediate payload beat
            xgmii_txd     <= tx_hold_data;
            xgmii_txc     <= 8'h00;
            tx_crc        <= crc32_var(tx_crc, tx_hold_data, 4'd8);
            tx_bytes_sent <= tx_bytes_sent + 16'd8;
            if (s_axis_tx_tvalid) begin
              tx_hold_data <= mask_keep(s_axis_tx_tdata, s_axis_tx_tkeep);
              tx_hold_len  <= count_keep(s_axis_tx_tkeep);
              tx_hold_last <= s_axis_tx_tlast;
            end else begin
              // Defensive fallback if upstream violates continuous-frame rule
              tx_hold_data <= 64'd0;
              tx_hold_len  <= 4'd0;
              tx_hold_last <= 1'b1;
            end
          end else if (tx_rem_bytes_full > 16'd8) begin
            // Zero-pad short frame (< 60B) toward 60B minimum before FCS
            xgmii_txd     <= tx_hold_data;
            xgmii_txc     <= 8'h00;
            tx_crc        <= crc32_var(tx_crc, tx_hold_data, 4'd8);
            tx_bytes_sent <= tx_bytes_sent + 16'd8;
            tx_hold_data  <= 64'd0;
            tx_hold_len   <= 4'd0;
          end else begin
            // Final 1..8 payload/pad bytes + 4B FCS + XGMII_TERM
            unique case (tx_rem_bytes_last)
              4'd1: begin
                xgmii_txd <= {{2{XGMII_IDLE}}, XGMII_TERM, tx_fcs_comb, tx_hold_data[7:0]};
                xgmii_txc <= 8'b1110_0000;
                tx_state  <= TX_IFG;
              end
              4'd2: begin
                xgmii_txd <= {XGMII_IDLE, XGMII_TERM, tx_fcs_comb, tx_hold_data[15:0]};
                xgmii_txc <= 8'b1100_0000;
                tx_state  <= TX_IFG;
              end
              4'd3: begin
                xgmii_txd <= {XGMII_TERM, tx_fcs_comb, tx_hold_data[23:0]};
                xgmii_txc <= 8'b1000_0000;
                tx_state  <= TX_IFG;
              end
              4'd4: begin
                xgmii_txd   <= {tx_fcs_comb, tx_hold_data[31:0]};
                xgmii_txc   <= 8'h00;
                tx_tail_d   <= {{7{XGMII_IDLE}}, XGMII_TERM};
                tx_tail_c   <= 8'b1111_1111;
                tx_tail_ifg <= 1'b0;
                tx_state    <= TX_TAIL;
              end
              4'd5: begin
                xgmii_txd   <= {tx_fcs_comb[23:0], tx_hold_data[39:0]};
                xgmii_txc   <= 8'h00;
                tx_tail_d   <= {{6{XGMII_IDLE}}, XGMII_TERM, tx_fcs_comb[31:24]};
                tx_tail_c   <= 8'b1111_1110;
                tx_tail_ifg <= 1'b0;
                tx_state    <= TX_TAIL;
              end
              4'd6: begin
                xgmii_txd   <= {tx_fcs_comb[15:0], tx_hold_data[47:0]};
                xgmii_txc   <= 8'h00;
                tx_tail_d   <= {{5{XGMII_IDLE}}, XGMII_TERM, tx_fcs_comb[31:16]};
                tx_tail_c   <= 8'b1111_1100;
                tx_tail_ifg <= 1'b0;
                tx_state    <= TX_TAIL;
              end
              4'd7: begin
                xgmii_txd   <= {tx_fcs_comb[7:0], tx_hold_data[55:0]};
                xgmii_txc   <= 8'h00;
                tx_tail_d   <= {{4{XGMII_IDLE}}, XGMII_TERM, tx_fcs_comb[31:8]};
                tx_tail_c   <= 8'b1111_1000;
                tx_tail_ifg <= 1'b0;
                tx_state    <= TX_TAIL;
              end
              default: begin // 4'd8
                xgmii_txd   <= tx_hold_data;
                xgmii_txc   <= 8'h00;
                tx_tail_d   <= {{3{XGMII_IDLE}}, XGMII_TERM, tx_fcs_comb};
                tx_tail_c   <= 8'b1111_0000;
                tx_tail_ifg <= 1'b1;
                tx_state    <= TX_TAIL;
              end
            endcase
          end
        end

        TX_TAIL: begin
          xgmii_txd <= tx_tail_d;
          xgmii_txc <= tx_tail_c;
          tx_state  <= tx_tail_ifg ? TX_IFG : TX_IDLE;
        end

        TX_IFG: begin
          xgmii_txd <= XGMII_IDLE_WORD;
          xgmii_txc <= 8'hFF;
          tx_state  <= TX_IDLE;
        end
      endcase
    end
  end

  // ===========================================================================
  // RX Stage 1: Lane-0 / Lane-4 Start Alignment Normalizer (rx_clk domain)
  // ===========================================================================
  logic        rx_lane4_mode;
  logic [31:0] rx_prev_hi_d;
  logic [3:0]  rx_prev_hi_c;
  logic [63:0] aln_d;
  logic [7:0]  aln_c;

  wire lane0_start = xgmii_rxc[0] && (xgmii_rxd[7:0]   == XGMII_START);
  wire lane4_start = xgmii_rxc[4] && (xgmii_rxd[39:32] == XGMII_START);

  always_ff @(posedge rx_clk) begin
    if (!rx_rst_n) begin
      rx_lane4_mode <= 1'b0;
      rx_prev_hi_d  <= {4{XGMII_IDLE}};
      rx_prev_hi_c  <= 4'b1111;
      aln_d         <= XGMII_IDLE_WORD;
      aln_c         <= 8'hFF;
    end else if (!rx_lane4_mode) begin
      if (lane0_start) begin
        aln_d <= xgmii_rxd;
        aln_c <= xgmii_rxc;
      end else if (lane4_start) begin
        rx_lane4_mode <= 1'b1;
        rx_prev_hi_d  <= xgmii_rxd[63:32];
        rx_prev_hi_c  <= xgmii_rxc[7:4];
        aln_d         <= {{4{XGMII_IDLE}}, xgmii_rxd[31:0]};
        aln_c         <= {4'b1111, xgmii_rxc[3:0]};
      end else begin
        aln_d <= xgmii_rxd;
        aln_c <= xgmii_rxc;
      end
    end else begin
      // Currently shifting by 4 bytes from a Lane-4 START
      if (rx_prev_hi_c != 4'b0000 && !(rx_prev_hi_c == 4'b0001 && rx_prev_hi_d[7:0] == XGMII_START)) begin
        // Saved upper half carried TERM/control of ending frame; flush it now
        aln_d <= {{4{XGMII_IDLE}}, rx_prev_hi_d};
        aln_c <= {4'b1111, rx_prev_hi_c};
        if (lane4_start) begin
          rx_lane4_mode <= 1'b1;
          rx_prev_hi_d  <= xgmii_rxd[63:32];
          rx_prev_hi_c  <= xgmii_rxc[7:4];
        end else begin
          rx_lane4_mode <= 1'b0;
        end
      end else begin
        aln_d <= {xgmii_rxd[31:0], rx_prev_hi_d};
        aln_c <= {xgmii_rxc[3:0], rx_prev_hi_c};
        if (xgmii_rxc[3:0] != 4'b0000) begin
          // TERM/control arrived in lower half and was just emitted in aln_d[63:32]
          if (lane4_start) begin
            rx_lane4_mode <= 1'b1;
            rx_prev_hi_d  <= xgmii_rxd[63:32];
            rx_prev_hi_c  <= xgmii_rxc[7:4];
          end else begin
            rx_lane4_mode <= 1'b0;
          end
        end else begin
          rx_prev_hi_d <= xgmii_rxd[63:32];
          rx_prev_hi_c <= xgmii_rxc[7:4];
        end
      end
    end
  end

  // ===========================================================================
  // RX Stage 2: Preamble/SFD Check, 1-Beat FCS Stripper & Parallel CRC-32 Check
  // ===========================================================================
  logic        rx_in_frame;
  logic        rx_have_prev;
  logic [63:0] rx_prev_d;
  logic [31:0] rx_crc;

  logic        rx_pend_valid;
  logic [63:0] rx_pend_tdata;
  logic [7:0]  rx_pend_tkeep;
  logic        rx_pend_fcs_err;

  wire aln_is_preamble_sfd = (aln_c == 8'h01) && (aln_d == XGMII_PREAMBLE_SFD);

  // Clean XGMII_TERM lane decode: lane t has TERM (0xFD, c=1), lanes 0..t-1 are data (c=0),
  // and lanes t+1..7 are XGMII_IDLE (0x07, c=1).
  wire term_lane0 = (aln_c == 8'b1111_1111) && (aln_d == {{7{XGMII_IDLE}}, XGMII_TERM});
  wire term_lane1 = (aln_c == 8'b1111_1110) && (aln_d[63:8]  == {{6{XGMII_IDLE}}, XGMII_TERM});
  wire term_lane2 = (aln_c == 8'b1111_1100) && (aln_d[63:16] == {{5{XGMII_IDLE}}, XGMII_TERM});
  wire term_lane3 = (aln_c == 8'b1111_1000) && (aln_d[63:24] == {{4{XGMII_IDLE}}, XGMII_TERM});
  wire term_lane4 = (aln_c == 8'b1111_0000) && (aln_d[63:32] == {{3{XGMII_IDLE}}, XGMII_TERM});
  wire term_lane5 = (aln_c == 8'b1110_0000) && (aln_d[63:40] == {{2{XGMII_IDLE}}, XGMII_TERM});
  wire term_lane6 = (aln_c == 8'b1100_0000) && (aln_d[63:48] == {XGMII_IDLE, XGMII_TERM});
  wire term_lane7 = (aln_c == 8'b1000_0000) && (aln_d[63:56] == XGMII_TERM);

  logic [31:0] rx_crc_after_prev8;
  assign rx_crc_after_prev8 = crc32_var(rx_crc, rx_prev_d, 4'd8);

  always_ff @(posedge rx_clk) begin
    if (!rx_rst_n) begin
      rx_in_frame      <= 1'b0;
      rx_have_prev     <= 1'b0;
      rx_prev_d        <= 64'd0;
      rx_crc           <= CRC32_INIT;
      rx_pend_valid    <= 1'b0;
      rx_pend_tdata    <= 64'd0;
      rx_pend_tkeep    <= 8'h00;
      rx_pend_fcs_err  <= 1'b0;
      m_axis_rx_tdata  <= 64'd0;
      m_axis_rx_tkeep  <= 8'h00;
      m_axis_rx_tvalid <= 1'b0;
      m_axis_rx_tlast  <= 1'b0;
      m_axis_rx_tuser  <= 1'b0;
      rx_good_frame_o  <= 1'b0;
      rx_crc_error_o   <= 1'b0;
    end else begin
      m_axis_rx_tvalid <= 1'b0;
      m_axis_rx_tlast  <= 1'b0;
      m_axis_rx_tuser  <= 1'b0;
      rx_good_frame_o  <= 1'b0;
      rx_crc_error_o   <= 1'b0;

      // Flush deferred 1..3 byte final beat from a prior lane 5/6/7 TERM
      if (rx_pend_valid) begin
        m_axis_rx_tdata  <= rx_pend_tdata;
        m_axis_rx_tkeep  <= rx_pend_tkeep;
        m_axis_rx_tvalid <= 1'b1;
        m_axis_rx_tlast  <= 1'b1;
        m_axis_rx_tuser  <= rx_pend_fcs_err;
        rx_good_frame_o  <= !rx_pend_fcs_err;
        rx_crc_error_o   <= rx_pend_fcs_err;
        rx_pend_valid    <= 1'b0;
      end

      if (!rx_in_frame) begin
        if (aln_is_preamble_sfd) begin
          rx_in_frame  <= 1'b1;
          rx_have_prev <= 1'b0;
          rx_crc       <= CRC32_INIT;
        end
      end else begin
        if (aln_c == 8'h00) begin
          if (!rx_have_prev) begin
            rx_prev_d    <= aln_d;
            rx_have_prev <= 1'b1;
          end else begin
            m_axis_rx_tdata  <= rx_prev_d;
            m_axis_rx_tkeep  <= 8'hFF;
            m_axis_rx_tvalid <= 1'b1;
            m_axis_rx_tlast  <= 1'b0;
            m_axis_rx_tuser  <= 1'b0;
            rx_crc           <= rx_crc_after_prev8;
            rx_prev_d        <= aln_d;
          end
        end else begin
          // Frame terminates (or framing error)
          rx_in_frame  <= 1'b0;
          rx_have_prev <= 1'b0;
          if (!rx_have_prev) begin
            // Illegal runt (< 8 bytes after SFD)
            rx_crc_error_o <= 1'b1;
          end else if (term_lane0) begin
            logic fcs_bad;
            fcs_bad = (~crc32_var(rx_crc, rx_prev_d, 4'd4) != rx_prev_d[63:32]);
            m_axis_rx_tdata  <= {32'd0, rx_prev_d[31:0]};
            m_axis_rx_tkeep  <= 8'h0F;
            m_axis_rx_tvalid <= 1'b1;
            m_axis_rx_tlast  <= 1'b1;
            m_axis_rx_tuser  <= fcs_bad;
            rx_good_frame_o  <= !fcs_bad;
            rx_crc_error_o   <= fcs_bad;
          end else if (term_lane1) begin
            logic fcs_bad;
            fcs_bad = (~crc32_var(rx_crc, rx_prev_d, 4'd5) != {aln_d[7:0], rx_prev_d[63:40]});
            m_axis_rx_tdata  <= {24'd0, rx_prev_d[39:0]};
            m_axis_rx_tkeep  <= 8'h1F;
            m_axis_rx_tvalid <= 1'b1;
            m_axis_rx_tlast  <= 1'b1;
            m_axis_rx_tuser  <= fcs_bad;
            rx_good_frame_o  <= !fcs_bad;
            rx_crc_error_o   <= fcs_bad;
          end else if (term_lane2) begin
            logic fcs_bad;
            fcs_bad = (~crc32_var(rx_crc, rx_prev_d, 4'd6) != {aln_d[15:0], rx_prev_d[63:48]});
            m_axis_rx_tdata  <= {16'd0, rx_prev_d[47:0]};
            m_axis_rx_tkeep  <= 8'h3F;
            m_axis_rx_tvalid <= 1'b1;
            m_axis_rx_tlast  <= 1'b1;
            m_axis_rx_tuser  <= fcs_bad;
            rx_good_frame_o  <= !fcs_bad;
            rx_crc_error_o   <= fcs_bad;
          end else if (term_lane3) begin
            logic fcs_bad;
            fcs_bad = (~crc32_var(rx_crc, rx_prev_d, 4'd7) != {aln_d[23:0], rx_prev_d[63:56]});
            m_axis_rx_tdata  <= {8'd0, rx_prev_d[55:0]};
            m_axis_rx_tkeep  <= 8'h7F;
            m_axis_rx_tvalid <= 1'b1;
            m_axis_rx_tlast  <= 1'b1;
            m_axis_rx_tuser  <= fcs_bad;
            rx_good_frame_o  <= !fcs_bad;
            rx_crc_error_o   <= fcs_bad;
          end else if (term_lane4) begin
            logic fcs_bad;
            fcs_bad = (~crc32_var(rx_crc, rx_prev_d, 4'd8) != aln_d[31:0]);
            m_axis_rx_tdata  <= rx_prev_d;
            m_axis_rx_tkeep  <= 8'hFF;
            m_axis_rx_tvalid <= 1'b1;
            m_axis_rx_tlast  <= 1'b1;
            m_axis_rx_tuser  <= fcs_bad;
            rx_good_frame_o  <= !fcs_bad;
            rx_crc_error_o   <= fcs_bad;
          end else if (term_lane5) begin
            m_axis_rx_tdata  <= rx_prev_d;
            m_axis_rx_tkeep  <= 8'hFF;
            m_axis_rx_tvalid <= 1'b1;
            m_axis_rx_tlast  <= 1'b0;
            m_axis_rx_tuser  <= 1'b0;
            rx_pend_valid    <= 1'b1;
            rx_pend_tdata    <= {56'd0, aln_d[7:0]};
            rx_pend_tkeep    <= 8'h01;
            rx_pend_fcs_err  <= (~crc32_var(rx_crc_after_prev8, aln_d, 4'd1) != aln_d[39:8]);
          end else if (term_lane6) begin
            m_axis_rx_tdata  <= rx_prev_d;
            m_axis_rx_tkeep  <= 8'hFF;
            m_axis_rx_tvalid <= 1'b1;
            m_axis_rx_tlast  <= 1'b0;
            m_axis_rx_tuser  <= 1'b0;
            rx_pend_valid    <= 1'b1;
            rx_pend_tdata    <= {48'd0, aln_d[15:0]};
            rx_pend_tkeep    <= 8'h03;
            rx_pend_fcs_err  <= (~crc32_var(rx_crc_after_prev8, aln_d, 4'd2) != aln_d[47:16]);
          end else if (term_lane7) begin
            m_axis_rx_tdata  <= rx_prev_d;
            m_axis_rx_tkeep  <= 8'hFF;
            m_axis_rx_tvalid <= 1'b1;
            m_axis_rx_tlast  <= 1'b0;
            m_axis_rx_tuser  <= 1'b0;
            rx_pend_valid    <= 1'b1;
            rx_pend_tdata    <= {40'd0, aln_d[23:0]};
            rx_pend_tkeep    <= 8'h07;
            rx_pend_fcs_err  <= (~crc32_var(rx_crc_after_prev8, aln_d, 4'd3) != aln_d[55:24]);
          end else begin
            // Malformed XGMII control character mid-frame: abort cleanly with tuser=1
            m_axis_rx_tdata  <= rx_prev_d;
            m_axis_rx_tkeep  <= 8'hFF;
            m_axis_rx_tvalid <= 1'b1;
            m_axis_rx_tlast  <= 1'b1;
            m_axis_rx_tuser  <= 1'b1;
            rx_crc_error_o   <= 1'b1;
          end
        end
      end
    end
  end

endmodule
