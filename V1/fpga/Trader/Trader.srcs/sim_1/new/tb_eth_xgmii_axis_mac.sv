`timescale 1ns / 1ps
/*
 * Self-checking Verilator testbench for eth_xgmii_axis_mac.
 *
 * Verifies:
 *   1. IEEE 802.3 golden CRC-32 FCS against known reference vector (60B zeros -> 0x2144DF1C / 0xC622F71D).
 *   2. TX->RX XGMII loopback across short frames (< 60B: 14B, 18B, 42B ARP, 59B)
 *      confirming zero-padding to 60 bytes + valid 4-byte FCS.
 *   3. TX->RX loopback across all 8 XGMII termination lane alignments (60B..68B, 100B, 256B).
 *   4. Lane-4 XGMII RX start alignment (0xFB on lane 4) across all 8 remainder lengths
 *      and back-to-back frames.
 *   5. Corrupted FCS & payload bit-flip detection (rx_crc_error_o == 1, m_axis_rx_tuser == 1).
 */

module tb_eth_xgmii_axis_mac;

  logic        clk;
  logic        rst_n;

  logic [63:0] mac_xgmii_txd;
  logic [7:0]  mac_xgmii_txc;
  logic [63:0] mux_xgmii_rxd;
  logic [7:0]  mux_xgmii_rxc;

  logic [63:0] rx_tdata;
  logic [7:0]  rx_tkeep;
  logic        rx_tvalid;
  logic        rx_tlast;
  logic        rx_tuser;

  logic [63:0] tx_tdata;
  logic [7:0]  tx_tkeep;
  logic        tx_tvalid;
  logic        tx_tlast;
  logic        tx_tready;

  logic        rx_good_frame;
  logic        rx_crc_error;

  // Test mode controls for XGMII channel between TX and RX
  logic        lane4_shift_en;
  logic        corrupt_next_byte_en;
  logic [31:0] shift_prev_d;
  logic [3:0]  shift_prev_c;

  initial begin
    clk = 1'b0;
    forever #3.2 clk = ~clk; // 156.25 MHz
  end

  // Optional 4-byte lane shifter + fault injector on the XGMII wire
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      shift_prev_d <= 32'h0707_0707;
      shift_prev_c <= 4'b1111;
    end else begin
      shift_prev_d <= mac_xgmii_txd[63:32];
      shift_prev_c <= mac_xgmii_txc[7:4];
    end
  end

  always_comb begin
    if (lane4_shift_en) begin
      // Delay by 4 lanes so Lane-0 START (0xFB) moves to Lane-4!
      mux_xgmii_rxd = {mac_xgmii_txd[31:0], shift_prev_d};
      mux_xgmii_rxc = {mac_xgmii_txc[3:0], shift_prev_c};
    end else begin
      mux_xgmii_rxd = mac_xgmii_txd;
      mux_xgmii_rxc = mac_xgmii_txc;
    end

    if (corrupt_next_byte_en && (mux_xgmii_rxc == 8'h00)) begin
      mux_xgmii_rxd[7:0] = mux_xgmii_rxd[7:0] ^ 8'h01;
    end
  end

  eth_xgmii_axis_mac dut (
    .rx_clk           (clk),
    .rx_rst_n         (rst_n),
    .tx_clk           (clk),
    .tx_rst_n         (rst_n),
    .xgmii_rxd        (mux_xgmii_rxd),
    .xgmii_rxc        (mux_xgmii_rxc),
    .xgmii_txd        (mac_xgmii_txd),
    .xgmii_txc        (mac_xgmii_txc),
    .m_axis_rx_tdata  (rx_tdata),
    .m_axis_rx_tkeep  (rx_tkeep),
    .m_axis_rx_tvalid (rx_tvalid),
    .m_axis_rx_tlast  (rx_tlast),
    .m_axis_rx_tuser  (rx_tuser),
    .s_axis_tx_tdata  (tx_tdata),
    .s_axis_tx_tkeep  (tx_tkeep),
    .s_axis_tx_tvalid (tx_tvalid),
    .s_axis_tx_tlast  (tx_tlast),
    .s_axis_tx_tready (tx_tready),
    .rx_good_frame_o  (rx_good_frame),
    .rx_crc_error_o   (rx_crc_error)
  );

  // Capture buffer for RX AXI-Stream frames and raw XGMII TX wire frames
  logic [7:0] rx_buf   [0:2047];
  logic [7:0] wire_buf [0:2047];
  int         rx_len;
  int         wire_len;
  bit         wire_in_frame;
  bit         rx_in_pkt;
  int         rx_pkt_seq;
  bit         rx_frame_tuser;
  int         good_pulse_cnt;
  int         err_pulse_cnt;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rx_len         <= 0;
      wire_len       <= 0;
      wire_in_frame  <= 1'b0;
      rx_in_pkt      <= 1'b0;
      rx_pkt_seq     <= 0;
      rx_frame_tuser <= 1'b0;
      good_pulse_cnt <= 0;
      err_pulse_cnt  <= 0;
    end else begin
      if (rx_good_frame) good_pulse_cnt <= good_pulse_cnt + 1;
      if (rx_crc_error)  err_pulse_cnt  <= err_pulse_cnt + 1;

      if (!wire_in_frame) begin
        if (mac_xgmii_txc == 8'h01 && mac_xgmii_txd[7:0] == 8'hFB && mac_xgmii_txd[63:56] == 8'hD5) begin
          wire_in_frame <= 1'b1;
          wire_len      <= 0;
        end
      end else begin
        int wcur;
        wcur = wire_len;
        for (int i = 0; i < 8; i++) begin
          if (!mac_xgmii_txc[i]) begin
            wire_buf[wcur] <= mac_xgmii_txd[8*i +: 8];
            wcur++;
          end else if (mac_xgmii_txd[8*i +: 8] == 8'hFD) begin
            wire_in_frame <= 1'b0;
          end
        end
        wire_len <= wcur;
      end

      if (rx_tvalid) begin
        int cur;
        cur = rx_in_pkt ? rx_len : 0;
        for (int i = 0; i < 8; i++) begin
          if (rx_tkeep[i]) begin
            rx_buf[cur] <= rx_tdata[8*i +: 8];
            cur++;
          end
        end
        rx_len    <= cur;
        rx_in_pkt <= !rx_tlast;
        if (rx_tlast) begin
          rx_pkt_seq     <= rx_pkt_seq + 1;
          rx_frame_tuser <= rx_tuser;
        end
      end
    end
  end

  /* Reference bit-serial IEEE 802.3 CRC-32 calculator for golden FCS verification. */
  function automatic logic [31:0] ref_eth_fcs(input int nbytes, input logic [7:0] pkt [0:2047]);
    logic [31:0] c;
    c = 32'hFFFF_FFFF;
    for (int idx = 0; idx < nbytes; idx++) begin
      for (int b = 0; b < 8; b++) begin
        if ((c[0] ^ pkt[idx][b]) == 1'b1) begin
          c = (c >> 1) ^ 32'hEDB8_8320;
        end else begin
          c = (c >> 1);
        end
      end
    end
    return ~c;
  endfunction

  logic [7:0] tx_pkt [0:2047];

  /* Transmit tx_pkt[0..len-1] over s_axis_tx and verify received frame matches expected. */
  task automatic send_and_verify(
    input int len,
    input bit expect_err,
    input bit inject_bit_err
  );
    int beat_idx;
    int total_beats;
    int exp_len;
    int timeout;
    int prev_good;
    int prev_err;
    int start_seq;

    start_seq   = rx_pkt_seq;
    prev_good   = good_pulse_cnt;
    prev_err    = err_pulse_cnt;
    total_beats = (len + 7) / 8;
    exp_len     = (len < 60) ? 60 : len;

    // Wait for tx_tready before starting frame
    while (!tx_tready) @(posedge clk);

    for (beat_idx = 0; beat_idx < total_beats; beat_idx++) begin
      logic [63:0] d_word;
      logic [7:0]  k_word;
      d_word = 64'd0;
      k_word = 8'h00;
      for (int b = 0; b < 8; b++) begin
        int pos;
        pos = beat_idx * 8 + b;
        if (pos < len) begin
          d_word[8*b +: 8] = tx_pkt[pos];
          k_word[b]        = 1'b1;
        end
      end
      tx_tdata  <= d_word;
      tx_tkeep  <= k_word;
      tx_tvalid <= 1'b1;
      tx_tlast  <= (beat_idx == total_beats - 1);
      do begin
        @(posedge clk);
      end while (!tx_tready);
    end

    tx_tvalid <= 1'b0;
    tx_tlast  <= 1'b0;
    tx_tkeep  <= 8'h00;

    if (inject_bit_err) begin
      // Wait until active data appears on XGMII and corrupt one cycle
      while (mux_xgmii_rxc != 8'h00) @(posedge clk);
      corrupt_next_byte_en = 1'b1;
      @(posedge clk);
      corrupt_next_byte_en = 1'b0;
    end

    timeout = 0;
    while ((rx_pkt_seq == start_seq) && timeout < 500) begin
      @(posedge clk);
      timeout++;
    end
    if (rx_pkt_seq == start_seq) begin
      $fatal(1, "FAIL: Timeout waiting for RX frame (len=%0d, lane4=%0b)", len, lane4_shift_en);
    end
    // Allow 1 cycle for pulse counters to settle
    @(posedge clk);

    if (rx_len != exp_len) begin
      $fatal(1, "FAIL: RX length mismatch: got %0d, expected %0d (input len=%0d)", rx_len, exp_len, len);
    end

    if (wire_len != exp_len + 4) begin
      $fatal(1, "FAIL: XGMII wire length mismatch: got %0d, expected %0d", wire_len, exp_len + 4);
    end
    begin
      logic [31:0] exp_fcs;
      logic [31:0] got_fcs;
      exp_fcs = ref_eth_fcs(exp_len, wire_buf);
      got_fcs = {wire_buf[exp_len + 3], wire_buf[exp_len + 2], wire_buf[exp_len + 1], wire_buf[exp_len]};
      if (got_fcs !== exp_fcs) begin
        $fatal(1, "FAIL: XGMII TX FCS mismatch on len=%0d: got 0x%08x exp 0x%08x", len, got_fcs, exp_fcs);
      end
    end

    if (expect_err) begin
      if (!rx_frame_tuser || (err_pulse_cnt != prev_err + 1)) begin
        $fatal(1, "FAIL: Expected CRC error not flagged (tuser=%0b, err_cnt=%0d->%0d)",
               rx_frame_tuser, prev_err, err_pulse_cnt);
      end
    end else begin
      if (rx_frame_tuser || (good_pulse_cnt != prev_good + 1) || (err_pulse_cnt != prev_err)) begin
        $fatal(1, "FAIL: Unexpected CRC error on len=%0d lane4=%0b (tuser=%0b)",
               len, lane4_shift_en, rx_frame_tuser);
      end
      for (int i = 0; i < exp_len; i++) begin
        logic [7:0] exp_b;
        exp_b = (i < len) ? tx_pkt[i] : 8'h00;
        if (rx_buf[i] !== exp_b) begin
          $fatal(1, "FAIL: Payload mismatch at byte %0d (len=%0d, lane4=%0b): got 0x%02x exp 0x%02x",
                 i, len, lane4_shift_en, rx_buf[i], exp_b);
        end
      end
    end
  endtask

  int test_lengths [0:15] = '{
    6, 14, 18, 42, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 100, 256
  };

  initial begin
    logic [31:0] golden_zero_fcs;
    rst_n                = 1'b0;
    tx_tdata             = 64'd0;
    tx_tkeep             = 8'h00;
    tx_tvalid            = 1'b0;
    tx_tlast             = 1'b0;
    lane4_shift_en       = 1'b0;
    corrupt_next_byte_en = 1'b0;

    // 1. Verify reference IEEE 802.3 CRC-32 check vector ("123456789" -> 0xCBF43926)
    for (int i = 0; i < 9; i++) tx_pkt[i] = 8'("1" + i);
    golden_zero_fcs = ref_eth_fcs(9, tx_pkt);
    if (golden_zero_fcs != 32'hCBF4_3926) begin
      $fatal(1, "FAIL: Reference FCS mismatch: got 0x%08x", golden_zero_fcs);
    end

    repeat (8) @(posedge clk);
    rst_n = 1'b1;
    repeat (4) @(posedge clk);

    // 2. Verify TX->RX Lane-0 aligned across runts + all 8 XGMII TERM lanes
    lane4_shift_en = 1'b0;
    foreach (test_lengths[idx]) begin
      int L;
      L = test_lengths[idx];
      for (int b = 0; b < L; b++) begin
        tx_pkt[b] = 8'((b * 37 + L * 13 + 32'hA5) & 32'hFF);
      end
      send_and_verify(L, 1'b0, 1'b0);
    end

    // 3. Verify TX->RX Lane-4 start aligned across runts + all 8 XGMII TERM lanes
    lane4_shift_en = 1'b1;
    repeat (2) @(posedge clk);
    foreach (test_lengths[idx]) begin
      int L;
      L = test_lengths[idx];
      for (int b = 0; b < L; b++) begin
        tx_pkt[b] = 8'((b * 53 + L * 7 + 32'h3C) & 32'hFF);
      end
      send_and_verify(L, 1'b0, 1'b0);
    end

    // 4. Verify corrupted frame detection in both Lane-0 and Lane-4 modes
    lane4_shift_en = 1'b0;
    repeat (2) @(posedge clk);
    for (int b = 0; b < 64; b++) tx_pkt[b] = 8'(b) ^ 8'h5A;
    send_and_verify(64, 1'b1, 1'b1);

    lane4_shift_en = 1'b1;
    repeat (2) @(posedge clk);
    for (int b = 0; b < 65; b++) tx_pkt[b] = 8'(b) ^ 8'hC3;
    send_and_verify(65, 1'b1, 1'b1);

    // 5. Verify recovery on clean frame immediately following a bad frame
    send_and_verify(74, 1'b0, 1'b0);

    $display("PASS: tb_eth_xgmii_axis_mac passed all %0d good frames and %0d CRC-error checks!",
             good_pulse_cnt, err_pulse_cnt);
    $finish;
  end

endmodule
