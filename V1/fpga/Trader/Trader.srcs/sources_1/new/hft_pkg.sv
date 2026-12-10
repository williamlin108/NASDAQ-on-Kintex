`timescale 1ns / 1ps
/*
 * Shared types, constants, and inter-module structs for the Kintex UltraScale+
 * 0+ NASDAQ ITCH/OUCH HFT engine (156.25 MHz, 64-bit AXI-Stream datapath).
 *
 * AXI-Stream byte-lane convention (matches Xilinx xxv_ethernet / Corundum):
 *   Wire byte i (0..7) within a 64-bit beat lives at tdata[8*i +: 8] with
 *   corresponding valid strobe tkeep[i].
 */

package hft_pkg;
  /* verilator lint_off UNUSEDPARAM */
  localparam int unsigned AXIS_DATA_W      = 64;
  localparam int unsigned AXIS_KEEP_W      = AXIS_DATA_W / 8;

  localparam int unsigned PRICE_BITS       = 10;
  localparam int unsigned NUM_PRICE_LEVELS = (1 << PRICE_BITS); // 1024 penny ticks ($10.24 window)
  localparam logic [31:0] PRICE_TICK       = 32'd100;           // $0.01 in ITCH Price(4) units
  localparam logic [31:0] DEFAULT_BASE_PX  = 32'd1_750_000;     // $175.0000 default window base

  localparam int unsigned HASH_WAYS        = 4;
  localparam int unsigned HASH_INDEX_BITS  = 14;                // 16,384 buckets/way -> 65,536 orders
  localparam int unsigned GEN_BITS         = 8;
  /* verilator lint_on UNUSEDPARAM */

  typedef enum logic {
    SIDE_BID = 1'b0,
    SIDE_ASK = 1'b1
  } side_e;

  typedef enum logic [3:0] {
    ITCH_OP_NONE        = 4'd0,
    ITCH_OP_ADD         = 4'd1, // 'A' or 'F'
    ITCH_OP_EXEC        = 4'd2, // 'E' or 'C'
    ITCH_OP_CANCEL      = 4'd3, // 'X'
    ITCH_OP_DELETE      = 4'd4, // 'D'
    ITCH_OP_REPLACE_DEL = 4'd5, // 'U' micro-op 1: full delete of orig_ref
    ITCH_OP_REPLACE_ADD = 4'd6, // 'U' micro-op 2: add new_ref (inherits side)
    ITCH_OP_TRADE_P     = 4'd7  // 'P' non-display match
  } itch_op_e;

  typedef enum logic [2:0] {
    OUCH_CMD_NONE        = 3'd0,
    OUCH_CMD_ENTER_LIMIT = 3'd1,
    OUCH_CMD_ENTER_IOC   = 3'd2,
    OUCH_CMD_CANCEL      = 3'd3,
    OUCH_CMD_REPLACE_IOC = 3'd4
  } ouch_cmd_e;

  typedef enum logic [2:0] {
    OUCH_EVT_NONE     = 3'd0,
    OUCH_EVT_ACCEPTED = 3'd1,
    OUCH_EVT_EXECUTED = 3'd2,
    OUCH_EVT_CANCELED = 3'd3,
    OUCH_EVT_REPLACED = 3'd4,
    OUCH_EVT_REJECTED = 3'd5
  } ouch_evt_e;

  typedef enum logic [2:0] {
    FSM_IDLE           = 3'd0,
    FSM_JOINING        = 3'd1,
    FSM_RESTING_ENTRY  = 3'd2,
    FSM_CANCEL_PENDING = 3'd3,
    FSM_SEEKING_PROFIT = 3'd4,
    FSM_SCRATCHING     = 3'd5,
    FSM_FLATTEN_STOP   = 3'd6,
    FSM_HALTED         = 3'd7
  } trader_state_e;

  typedef struct packed {
    logic                  valid;
    itch_op_e              op;
    logic [63:0]           order_ref;
    side_e                 side;
    logic [31:0]           price;
    logic [PRICE_BITS-1:0] price_idx;
    logic                  price_in_range;
    logic [31:0]           shares;
    logic                  printable;
    logic [47:0]           timestamp_ns;
  } itch_event_t;

  typedef struct packed {
    logic        valid;
    side_e       resting_side; // SIDE_ASK hit => aggressive buy; SIDE_BID hit => aggressive sell
    logic [31:0] shares;
    logic        printable;
    logic [47:0] timestamp_ns;
  } exec_flow_t;

  typedef struct packed {
    logic                  bid_valid;
    logic [PRICE_BITS-1:0] best_bid_idx;
    logic [31:0]           best_bid_shares;
    logic                  ask_valid;
    logic [PRICE_BITS-1:0] best_ask_idx;
    logic [31:0]           best_ask_shares;
    logic                  my_order_active;
    side_e                 my_order_side;
    logic [PRICE_BITS-1:0] my_order_idx;
    logic [31:0]           my_shares_before;
    logic [31:0]           my_shares_after;
    logic [31:0]           queried_bid_shares;
    logic [31:0]           queried_ask_shares;
  } bbo_queue_t;

  typedef struct packed {
    logic signed [31:0] dv_buy;
    logic signed [31:0] dv_sell;
    logic signed [31:0] net_flow;
    logic [31:0]        rolling_buy_vol;
    logic [31:0]        rolling_sell_vol;
  } vol_signal_t;

  typedef struct packed {
    logic                  valid;
    ouch_cmd_e             cmd;
    side_e                 side;
    logic [PRICE_BITS-1:0] price_idx;
    logic [31:0]           price;
    logic [31:0]           shares;
    logic [31:0]           orig_token;
    logic [31:0]           new_token;
  } ouch_tx_cmd_t;

  typedef struct packed {
    logic        valid;
    ouch_evt_e   evt;
    logic [31:0] token;
    logic [63:0] order_ref;
    logic [31:0] exec_shares;
    logic [31:0] exec_price;
  } ouch_rx_evt_t;

  /* Byte-swap helpers from little-endian AXI-Stream byte lanes to big-endian scalars. */
  function automatic logic [15:0] bswap16(input logic [15:0] v);
    return {v[7:0], v[15:8]};
  endfunction

  function automatic logic [31:0] bswap32(input logic [31:0] v);
    return {v[7:0], v[15:8], v[23:16], v[31:24]};
  endfunction

  function automatic logic [47:0] bswap48(input logic [47:0] v);
    return {v[7:0], v[15:8], v[23:16], v[31:24], v[39:32], v[47:40]};
  endfunction

  function automatic logic [63:0] bswap64(input logic [63:0] v);
    return {v[7:0], v[15:8], v[23:16], v[31:24], v[39:32], v[47:40], v[55:48], v[63:56]};
  endfunction

  /* Exact division by 100 for unsigned deltas <= 10,000,000 using multiply-shift (0 DSP/dividers). */
  function automatic logic [31:0] div100_exact(input logic [31:0] delta);
    logic [69:0] prod;
    prod = 70'(delta) * 70'd1374389535;
    return 32'(prod >> 37);
  endfunction

  /* Convert raw ITCH Price(4) to local tick index relative to base_price; sets in_range. */
  function automatic logic [PRICE_BITS:0] price_to_idx_checked(
    input logic [31:0] raw_price,
    input logic [31:0] base_price
  );
    logic [31:0] delta;
    logic [31:0] ticks;
    if (raw_price < base_price) begin
      return '0; // bit[PRICE_BITS]=0 => out of range
    end
    delta = raw_price - base_price;
    ticks = div100_exact(delta);
    if ((ticks * PRICE_TICK) != delta || ticks >= NUM_PRICE_LEVELS) begin
      return '0;
    end
    return {1'b1, ticks[PRICE_BITS-1:0]};
  endfunction

  /* Convert local tick index back to raw ITCH Price(4). */
  function automatic logic [31:0] idx_to_price(
    input logic [PRICE_BITS-1:0] idx,
    input logic [31:0]           base_price
  );
    return base_price + (32'(idx) * PRICE_TICK);
  endfunction

endpackage
