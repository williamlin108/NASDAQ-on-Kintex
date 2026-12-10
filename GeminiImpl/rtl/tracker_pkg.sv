`timescale 1ns / 1ps
/*
 * tracker_pkg: shared types, constants and helpers for the GeminiImpl ITCH spread tracker.
 *
 * Every module boundary in GeminiImpl uses the structs below; see docs/interfaces.md for
 * the timing contract of each stream. Spec: master-prompt/ITCH spread tracker FPGA handoff
 * (2026-12-09).
 *
 * Conventions used everywhere:
 *   - Byte streams are 64 bits per beat, byte 0 (first on the wire) in tdata[7:0].
 *   - Network/ITCH fields are big-endian on the wire and plain numbers in the structs.
 *   - side = 1 means buy ('B'), side = 0 means sell ('S').
 *   - Prices are ITCH Price(4): 100 = $0.01 = one tick.
 */

// A shared package: each module uses only some of these, so unused-parameter warnings
// from a single-module lint are noise.
/* verilator lint_off UNUSEDPARAM */
package tracker_pkg;

  // ---------------------------------------------------------------------------
  // Sizes fixed by the handoff
  // ---------------------------------------------------------------------------
  localparam int WINDOW_TICKS = 32;     // level window registers per side
  localparam int TABLE_TICKS  = 1024;   // level table BRAM ticks per side
  localparam int IDX_W        = 10;     // log2(TABLE_TICKS)
  localparam int WIDX_W       = 5;      // log2(WINDOW_TICKS)
  localparam int LEVEL_W      = 24;     // shares per level (table and window)
  localparam int GEN_W        = 16;     // generation counter width
  localparam int MINI_N       = 32;     // mini array entries
  localparam int HASH_ROWS_W  = 14;     // 16K hashmap rows, row = ref[13:0]
  localparam int HASH_WAYS    = 4;      // entries per hashmap row

  // ---------------------------------------------------------------------------
  // Fault codes (one global latched fault; first code wins)
  // ---------------------------------------------------------------------------
  typedef enum logic [3:0] {
    FC_NONE           = 4'd0,
    FC_SEQ_GAP        = 4'd1,   // udp_mold_parser: MoldUDP64 sequence gap
    FC_BAD_CRC        = 4'd2,   // eth_rx_mac: FCS mismatch
    FC_OVERRUN        = 4'd3,   // eth_rx_mac: word arrived while ready was low
    FC_HASH_FULL      = 4'd4,   // order_hashmap: insert into a row with 4 valid entries
    FC_NEGATIVE       = 4'd5,   // any module: a share count would go below 0
    FC_MINI_OVERFLOW  = 4'd6,   // queue_position: more than MINI_N adds while in flight
    FC_ACK_TIMEOUT    = 4'd7,   // queue_position: no OUCH Accepted within ACK_TIMEOUT
    FC_CLAIM_TIMEOUT  = 4'd8,   // queue_position: our add not seen within CLAIM_TIMEOUT
    FC_QUEUE_IDENTITY = 4'd9,   // queue_position: level != before + ours + after
    FC_EXEC_BEHIND    = 4'd10,  // queue_position: execution hit an order behind us
    FC_CROSSED        = 4'd11,  // level_book: best bid >= best ask in the trading window
    FC_EMPTY_SIDE     = 4'd12   // level_book: a window side is empty in the trading window
  } fault_code_e;

  // ---------------------------------------------------------------------------
  // Decoded ITCH message (itch_parser -> everything downstream)
  // ---------------------------------------------------------------------------
  typedef struct packed {
    logic [7:0]  mtype;      // ASCII type: A F E C X D U P Q B S H
    logic [47:0] ts;         // ns since midnight
    logic [63:0] ref_num;    // order ref; original ref for U
    logic [63:0] new_ref;    // U only: new order ref
    logic        side;       // A, F, P: 1 = buy
    logic [31:0] price;      // A, F, P: price; U: new price; C: execution price; Q: cross price
    logic [31:0] shares;     // A, F, P: shares; E, C, X: shares; U: new shares; Q: low 32 bits
    logic        printable;  // C only: 1 when printable = 'Y'
    logic [7:0]  code;       // S: event code; H: trading state; Q: cross type
  } itch_msg_t;

  // ---------------------------------------------------------------------------
  // Delta: one signed level update, produced by order_hashmap in message order
  // ---------------------------------------------------------------------------
  typedef struct packed {
    logic [7:0]       mtype;     // message that caused it: A F E C X D U
    logic [47:0]      ts;        // timestamp of that message
    logic [63:0]      ref_num;   // ref of the affected order (new ref for the U add half)
    logic             side;      // side stored with / carried by the order
    logic [31:0]      price;     // order's resting price (C uses the stored price too)
    logic             in_table;  // price maps inside the level table
    logic [IDX_W-1:0] idx;       // level table index of price (valid when in_table)
    logic             add;       // 1: level += shares (A, F, U new half); 0: level -= shares
    logic [31:0]      shares;    // magnitude of the change
    logic [GEN_W-1:0] gen;       // generation stored with (or stamped on) the order
    logic             gone;      // the order left the book (remaining hit 0, D, U old half)
  } delta_t;

  // ---------------------------------------------------------------------------
  // OUCH (testbench model only in this demo)
  // ---------------------------------------------------------------------------
  typedef struct packed {
    logic        is_cancel;  // 0: enter order, 1: cancel order `token`
    logic [31:0] token;      // our order token (counts up from 1); not the ITCH ref
    logic        side;       // 1 = buy
    logic [31:0] shares;
    logic [31:0] price;
  } order_req_t;

  typedef enum logic [1:0] {
    OUCH_ACCEPTED = 2'd0,
    OUCH_EXECUTED = 2'd1,
    OUCH_CANCELED = 2'd2
  } ouch_kind_e;

  typedef struct packed {
    ouch_kind_e  kind;
    logic [31:0] token;      // token of the order this event is about
    logic [63:0] order_ref;  // ACCEPTED: exchange order ref, the ref our ITCH add carries
    logic [31:0] shares;     // EXECUTED: shares filled; CANCELED: shares canceled
    logic [31:0] price;      // EXECUTED: fill price
  } ouch_evt_t;

  // ---------------------------------------------------------------------------
  // Spread logger record
  // ---------------------------------------------------------------------------
  typedef struct packed {
    logic [47:0] ts;          // timestamp of the latest message
    logic        both_sides;  // best bid and best ask both exist (else spread = 0)
    logic [31:0] spread;      // best ask - best bid, Price(4) units
    logic [31:0] shares_before;  // shares ahead of our order
    logic [31:0] shares_after;   // shares behind our order
  } log_rec_t;

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  // Maps a price to {in_table, idx} with the handoff's multiply-shift (no divider).
  function automatic logic [IDX_W:0] price_to_idx(input logic [31:0] price,
                                                  input logic [31:0] open_price);
    logic [31:0] diff;
    logic [45:0] tick;
    diff = price - open_price;
    // (diff * 5243) >> 19 is diff / 100 for whole-cent prices across the table.
    tick = ({14'd0, diff} * 46'd5243) >> 19;
    // Below OPEN_PRICE (diff wrapped) or past the last tick is outside the table.
    if (price < open_price || tick >= 46'(TABLE_TICKS)) return '0;
    return {1'b1, tick[IDX_W-1:0]};
  endfunction

  // Maps a level table index back to its whole-cent price.
  function automatic logic [31:0] idx_to_price(input logic [IDX_W-1:0] idx,
                                               input logic [31:0] open_price);
    return open_price + 32'(idx) * 32'd100;
  endfunction

endpackage
/* verilator lint_on UNUSEDPARAM */
