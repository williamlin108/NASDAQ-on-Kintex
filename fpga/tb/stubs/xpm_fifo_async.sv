`timescale 1ns / 1ps
/*
 * xpm_fifo_async stub: lint/simulation-only behavioural model of the Xilinx XPM async FIFO,
 * covering only what sfp2_tx_cdc uses (FWFT read mode, prog_full, rd_data_count). Never add
 * this file to the Vivado project; Vivado uses the real XPM library.
 *
 * It is not a real clock-domain crossing: occupancy is wr_ptr - rd_ptr seen instantly by
 * both sides. Testbenches either drive both clocks from one source or offset them by a fixed
 * phase, which this model handles exactly. The real FIFO reports rd_data_count late, never
 * early, so a design that works with the instant count here is also safe on hardware.
 */
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module xpm_fifo_async #(
  parameter string FIFO_MEMORY_TYPE    = "auto",
  parameter int    FIFO_WRITE_DEPTH    = 2048,
  parameter int    WRITE_DATA_WIDTH    = 32,
  parameter int    READ_DATA_WIDTH     = 32,
  parameter string READ_MODE           = "std",
  parameter int    FIFO_READ_LATENCY   = 1,
  parameter int    PROG_FULL_THRESH    = 10,
  parameter int    RD_DATA_COUNT_WIDTH = 1,
  parameter int    WR_DATA_COUNT_WIDTH = 1,
  parameter int    CDC_SYNC_STAGES     = 2,
  parameter string USE_ADV_FEATURES    = "0707"
) (
  input  logic                           rst,
  input  logic                           wr_clk,
  input  logic                           wr_en,
  input  logic [WRITE_DATA_WIDTH-1:0]    din,
  output logic                           full,
  output logic                           prog_full,
  output logic                           wr_rst_busy,
  output logic                           overflow,
  input  logic                           rd_clk,
  input  logic                           rd_en,
  output logic [READ_DATA_WIDTH-1:0]     dout,
  output logic                           empty,
  output logic [RD_DATA_COUNT_WIDTH-1:0] rd_data_count,
  output logic                           rd_rst_busy,
  output logic                           underflow
);

  localparam int AW = $clog2(FIFO_WRITE_DEPTH);

  logic [WRITE_DATA_WIDTH-1:0] mem [FIFO_WRITE_DEPTH];
  logic [AW:0] wr_ptr, rd_ptr, used;

  assign used          = wr_ptr - rd_ptr;
  assign full          = (used == (AW+1)'(FIFO_WRITE_DEPTH));
  assign prog_full     = (used >= (AW+1)'(PROG_FULL_THRESH));
  assign empty         = (used == '0);
  assign dout          = mem[rd_ptr[AW-1:0]];
  assign rd_data_count = RD_DATA_COUNT_WIDTH'(used);
  assign wr_rst_busy   = 1'b0;
  assign rd_rst_busy   = 1'b0;

  always_ff @(posedge wr_clk) begin
    if (rst) begin
      wr_ptr   <= '0;
      overflow <= 1'b0;
    end else begin
      overflow <= wr_en && full;
      if (wr_en && !full) begin
        mem[wr_ptr[AW-1:0]] <= din;
        wr_ptr <= wr_ptr + 1'b1;
      end
    end
  end

  always_ff @(posedge rd_clk) begin
    if (rst) begin
      rd_ptr    <= '0;
      underflow <= 1'b0;
    end else begin
      underflow <= rd_en && empty;
      if (rd_en && !empty) rd_ptr <= rd_ptr + 1'b1;
    end
  end

endmodule
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */
