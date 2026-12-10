`timescale 1ns / 1ps
/*
 * IBUFDS stub: lint/simulation-only model of the UltraScale+ differential input buffer
 * primitive used in main.sv for the 100 MHz oscillator. Vivado uses its own primitive;
 * never add this file to the Vivado project.
 */

// The negative leg is only meaningful in silicon.
/* verilator lint_off UNUSEDSIGNAL */
module IBUFDS (
  input  logic I,
  input  logic IB,
  output logic O
);
  assign O = I;
endmodule
/* verilator lint_on UNUSEDSIGNAL */
