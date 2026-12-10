`timescale 1ns / 1ps
/*
 * sfp2_tx_cdc: carries sfp2_tx's XGMII words from clk (tx_mii_clk_0) into SFP 2's transmit
 * clock (tx_mii_clk_1) and drives the IP's tx_mii_d_1 / tx_mii_c_1.
 *
 * The two clocks come from the same QPLL (same frequency, unknown phase), so this is the
 * design's one clock crossing outside the Ethernet IP. It uses an XPM async FIFO, which
 * brings its own CDC constraints.
 *
 * Cut-through: sfp2_tx writes a frame's words on consecutive cycles with no gaps, and both
 * clocks run at exactly the same rate, so the reader starts a frame as soon as START_WORDS of
 * it are in the FIFO (rd_data_count never over-reports) instead of waiting for all of it.
 * From then on one word is written and one read per cycle, so the margin stays START_WORDS
 * words. Should the FIFO ever run dry mid-frame anyway, the reader ends the frame with an
 * XGMII error word (the host's NIC drops it as a bad frame), counts it in underruns, and
 * discards the frame's late words. After each frame it sends GAP idle words (IFG >= 12 bytes).
 */
module sfp2_tx_cdc #(
  parameter int GAP         = 2,
  parameter int START_WORDS = 4     // words in the FIFO before a frame starts on the wire
) (
  // write side (clk)
  input  logic        wr_clk,
  input  logic        wr_rst,            // synchronous to wr_clk, active high
  input  logic        wr_en,
  input  logic [76:0] wr_data,           // {sof, nwords[3:0], xgmii_c[7:0], xgmii_d[63:0]}
  output logic        prog_full,
  // read side (tx_mii_clk_1)
  input  logic        rd_clk,
  input  logic        rd_rst,            // synchronous to rd_clk, active high
  output logic [63:0] xgmii_txd,
  output logic [7:0]  xgmii_txc,
  output logic [15:0] underruns          // frames cut short because the FIFO ran dry (rd_clk)
);

  localparam logic [63:0] IDLE_D = {8{8'h07}};
  localparam logic [7:0]  IDLE_C = 8'hFF;
  localparam logic [63:0] ERROR_D = {8{8'hFE}};

  logic [76:0] dout;
  logic        empty, rd_en, rd_rst_busy;
  logic [6:0]  rd_count;

  // Unused status outputs of the XPM FIFO.
  /* verilator lint_off UNUSEDSIGNAL */
  logic        full, wr_rst_busy, overflow, underflow;
  /* verilator lint_on UNUSEDSIGNAL */

  xpm_fifo_async #(
    .FIFO_MEMORY_TYPE    ("distributed"),
    .FIFO_WRITE_DEPTH    (64),
    .WRITE_DATA_WIDTH    (77),
    .READ_DATA_WIDTH     (77),
    .READ_MODE           ("fwft"),
    .FIFO_READ_LATENCY   (0),
    .PROG_FULL_THRESH    (40),
    .RD_DATA_COUNT_WIDTH (7),
    .WR_DATA_COUNT_WIDTH (7),
    .CDC_SYNC_STAGES     (2),
    .USE_ADV_FEATURES    ("0403")    // overflow, prog_full, rd_data_count
  ) u_fifo (
    .rst           (wr_rst),
    .wr_clk        (wr_clk),
    .wr_en         (wr_en),
    .din           (wr_data),
    .full          (full),
    .prog_full     (prog_full),
    .wr_rst_busy   (wr_rst_busy),
    .overflow      (overflow),
    .rd_clk        (rd_clk),
    .rd_en         (rd_en),
    .dout          (dout),
    .empty         (empty),
    .rd_data_count (rd_count),
    .rd_rst_busy   (rd_rst_busy),
    .underflow     (underflow)
  );

  typedef enum logic [1:0] {R_IDLE, R_SEND, R_GAP} rstate_e;
  rstate_e    rstate;
  logic [3:0] left;                      // words of the current frame still to send
  logic [1:0] gap_cnt;
  logic       frame_ready;

  logic [6:0]  need;                     // words needed before this frame may start

  assign need        = ({3'd0, dout[75:72]} < 7'(START_WORDS)) ? {3'd0, dout[75:72]}
                                                                 : 7'(START_WORDS);
  assign frame_ready = !empty && !rd_rst_busy && dout[76] && (rd_count >= need);
  assign rd_en       = ((rstate == R_SEND) && !empty) ||
                       ((rstate == R_IDLE) && frame_ready) ||
                       // drop a stray non-start word (the rest of a frame cut short)
                       ((rstate == R_IDLE) && !empty && !rd_rst_busy && !dout[76]);

  /* Send frames as they arrive, with GAP idle words between them. */
  always_ff @(posedge rd_clk) begin
    if (rd_rst) begin
      rstate    <= R_IDLE;
      left      <= '0;
      gap_cnt   <= '0;
      underruns <= '0;
      xgmii_txd <= IDLE_D;
      xgmii_txc <= IDLE_C;
    end else begin
      xgmii_txd <= IDLE_D;
      xgmii_txc <= IDLE_C;
      case (rstate)
        R_IDLE: begin
          if (frame_ready) begin
            xgmii_txd <= dout[63:0];
            xgmii_txc <= dout[71:64];
            left      <= dout[75:72] - 4'd1;
            rstate    <= (dout[75:72] == 4'd1) ? R_GAP : R_SEND;
            gap_cnt   <= 2'(GAP - 1);
          end
        end
        R_SEND: begin
          if (empty) begin
            // ran dry: end the frame as an error; its late words are dropped in R_IDLE
            xgmii_txd <= ERROR_D;
            xgmii_txc <= IDLE_C;
            underruns <= underruns + 16'd1;
            rstate    <= R_GAP;
          end else begin
            xgmii_txd <= dout[63:0];
            xgmii_txc <= dout[71:64];
            left      <= left - 4'd1;
            if (left == 4'd1) rstate <= R_GAP;
          end
        end
        R_GAP: begin
          if (gap_cnt == 2'd0) rstate <= R_IDLE;
          else gap_cnt <= gap_cnt - 2'd1;
        end
        default: rstate <= R_IDLE;
      endcase
    end
  end

endmodule
