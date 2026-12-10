`timescale 1ns / 1ps
/*
 * delay_align: fixed-latency delay line (valid + data) for order_hashmap.
 *
 * The handoff's datapath diagram delays A and F "the same cycles as the hashmap lookup" so
 * every delta leaves in message order. order_hashmap pushes every operation's message
 * fields (A/F delta fields, plus the lookup ops' type, ts and shares) through this line in
 * parallel with the UltraRAM read, so they arrive in the same cycle as the row they need.
 * DEPTH must equal the RAM read latency.
 */
module delay_align #(
  parameter int WIDTH = 8,   // data bits carried alongside each valid
  parameter int DEPTH = 3    // cycles of delay (>= 1)
) (
  input  logic             clk,
  input  logic             rst,
  input  logic             in_valid,
  input  logic [WIDTH-1:0] in_data,
  output logic             out_valid,
  output logic [WIDTH-1:0] out_data
);

  logic [DEPTH-1:0] v;
  logic [WIDTH-1:0] data [DEPTH];

  // Shifts the valid bits; they reset so no phantom operation leaves after rst.
  always_ff @(posedge clk) begin
    if (rst) begin
      v <= '0;
    end else begin
      v[0] <= in_valid;
      for (int i = 1; i < DEPTH; i++) v[i] <= v[i-1];
    end
  end

  // Shifts the data; no reset needed because the valid bits qualify it.
  always_ff @(posedge clk) begin
    data[0] <= in_data;
    for (int i = 1; i < DEPTH; i++) data[i] <= data[i-1];
  end

  assign out_valid = v[DEPTH-1];
  assign out_data  = data[DEPTH-1];

endmodule
