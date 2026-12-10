`timescale 1ns / 1ps
/*
 * order_hashmap: per-order hashmap (UltraRAM) that turns every decoded ITCH book message
 * into at most one delta, in message order, at a fixed latency.
 *
 * Spec: handoff "ITCH message handling", "Spread tracker data structures" (hashmap layout)
 * and "Timing and pipeline"; ports and delta table in docs/interfaces.md.
 *
 * Memory: 16K rows x 4 entries x 157 bits (628-bit rows, still 9 URAM columns = 36 URAMs),
 * row = ref[13:0], full ref kept as the tag. One read port, one write port, synchronous read.
 * Besides the handoff's 146-bit layout each entry stores {in_table, idx} of its price,
 * computed once when the order is inserted (the level table base OPEN_PRICE is fixed at
 * build time, so a stored index never goes stale). Lookups read it instead of running
 * price_to_idx on the stored price in S4, which was the design's critical path.
 *
 * Every operation (A/F insert, E/C/X/D lookup, the two halves of U, setgen) is one row
 * read-modify-write flowing down a fixed pipeline that never stalls:
 *
 *   S0   issue register; the row address goes to the RAM; price_to_idx(message price) starts
 *        (the only price_to_idx in the module: inserts store its result in the entry).
 *   S1-3 RAM read latency RD_LAT = 3 (URAM output register + 2 cascade pipeline registers,
 *        chosen so a 36-block URAM cascade closes at 6.4 ns). The message fields ride
 *        alongside in delay_align, so A/F (which need no lookup) keep message order.
 *   S3   forward: newer row writes replace the stale RAM data; compare the 4 tags
 *        (registered into S4).
 *   S4   modify: correct for the op one ahead (still being written), then apply the op.
 *   S5   output: the delta is valid and the row is written back in the same cycle.
 *
 * Latency: a message accepted at edge N (s_valid && s_ready high in the cycle before it)
 * has its delta in the cycle that starts 6 edges later; the U new-ref half one cycle after.
 *
 * Forwarding: the read of an op issued at edge t misses the writes of the 5 ops issued just
 * before it. In S3 the 4 oldest of those come from the S5 register and a 3-deep history
 * of written rows; the op one ahead is applied in S4 from its S5 register (see s4_* below).
 */
module order_hashmap
  import tracker_pkg::*;
#(
  parameter logic [31:0] OPEN_PRICE = 32'd2_000_000
) (
  input  logic             clk,
  input  logic             rst,
  // The parser's struct carries fields (printable, code, ...) this module has no use for.
  /* verilator lint_off UNUSEDSIGNAL */
  input  itch_msg_t        s_msg,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic             s_valid,
  output logic             s_ready,
  input  logic             hold,
  input  logic [GEN_W-1:0] gen_cur,
  input  logic             setgen_valid,
  input  logic [63:0]      setgen_ref,
  input  logic [GEN_W-1:0] setgen_gen,
  output logic             setgen_ready,
  output delta_t           d,
  output logic             d_valid,
  output logic             pipe_empty,
  output logic             fault_req,
  output fault_code_e      fault_code
);

  localparam int ROWS   = 1 << HASH_ROWS_W;
  localparam int RD_LAT = 3;   // RAM read latency, see the header
  localparam int WAY_W  = $clog2(HASH_WAYS);

  // One hashmap entry: the handoff's 1 + 64 + 32 + 32 + 1 + 16 = 146 bits, plus the price's
  // table index (1 + IDX_W = 11 bits) so lookups need no price_to_idx: 157 bits.
  typedef struct packed {
    logic             valid;
    logic [63:0]      ref_num;
    logic [31:0]      price;
    logic [31:0]      shares;   // remaining shares
    logic             side;
    logic [GEN_W-1:0] gen;
    logic             in_table; // price_to_idx(price) at insert
    logic [IDX_W-1:0] idx;
  } entry_t;

  typedef entry_t [HASH_WAYS-1:0] row_t;   // 628 bits
  localparam int ROW_W = $bits(row_t);

  typedef logic [WAY_W-1:0]       way_t;
  typedef logic [HASH_ROWS_W-1:0] rowidx_t;

  typedef enum logic [2:0] {
    OP_INSERT,   // A, F
    OP_UNEW,     // second half of U: insert new_ref with the old order's side
    OP_DEC,      // E, C, X: shares -= msg shares, delete at 0
    OP_DEL,      // D, first half of U: delete, delta = remaining shares
    OP_SETGEN    // queue_position's setgen: entry gen = setgen_gen, no delta
  } op_kind_e;

  // One operation as it travels down the pipeline.
  typedef struct packed {
    op_kind_e         kind;
    logic [63:0]      key;       // ref looked up / inserted (new ref for OP_UNEW)
    logic [7:0]       mtype;
    logic [47:0]      ts;
    logic             side;      // A/F side (OP_UNEW takes the old entry's side in S4)
    logic [31:0]      price;     // A/F/U message price
    logic [31:0]      shares;    // message shares
    logic [GEN_W-1:0] gen;       // OP_SETGEN value
    logic             in_table;  // price_to_idx(price), filled entering delay_align
    logic [IDX_W-1:0] idx;
  } op_t;

  // Result of S4, held in S5 while the delta is out and the row is written.
  typedef struct packed {
    logic        dv;            // emit d
    delta_t      d;             // d.price/in_table/idx are the entry's for every hit op
    logic        gen_from_cur;  // insert delta: d.gen = gen_cur in the emit cycle
    row_t        row;           // row to write; an inserted entry gets gen_cur at S5
    logic        ins;           // an entry was inserted at `way`
    way_t        way;           // the entry this op found or created
    logic        hit;           // the op found (or created) its entry
    logic        live;          // that entry still exists after the op
    logic        fault;
    fault_code_e fcode;
  } out_t;

  // ---------------------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------------------

  // Says whether an ITCH type changes the book (everything else is consumed silently).
  function automatic logic is_book(input logic [7:0] mtype);
    return mtype inside {"A", "F", "E", "C", "X", "D", "U"};
  endfunction

  // The helpers below take whole structs and each uses only the fields its op needs.
  /* verilator lint_off UNUSEDSIGNAL */

  // Turns a book message into its first (for U: only the old-ref) pipeline operation.
  function automatic op_t msg_to_op(input itch_msg_t m);
    op_t o;
    o          = '0;
    o.key      = m.ref_num;
    o.mtype    = m.mtype;
    o.ts       = m.ts;
    o.side     = m.side;
    o.price    = m.price;
    o.shares   = m.shares;
    unique case (m.mtype)
      "A", "F":      o.kind = OP_INSERT;
      "E", "C", "X": o.kind = OP_DEC;
      default:       o.kind = OP_DEL;   // D and U (old-ref half)
    endcase
    return o;
  endfunction

  // Builds the setgen operation.
  function automatic op_t setgen_to_op(input logic [63:0] r, input logic [GEN_W-1:0] g);
    op_t o;
    o      = '0;
    o.kind = OP_SETGEN;
    o.key  = r;
    o.gen  = g;
    return o;
  endfunction

  // Converts a one-hot (or zero) way vector to its index.
  function automatic way_t onehot_to_way(input logic [HASH_WAYS-1:0] oh);
    way_t w;
    w = '0;
    for (int i = 0; i < HASH_WAYS; i++) if (oh[i]) w = way_t'(i);
    return w;
  endfunction

  // Returns {row full, lowest free way}.
  function automatic logic [WAY_W:0] first_free(input row_t r);
    way_t w;
    logic full;
    w    = '0;
    full = 1'b1;
    for (int i = HASH_WAYS - 1; i >= 0; i--) begin
      if (!r[i].valid) begin
        w    = way_t'(i);
        full = 1'b0;
      end
    end
    return {full, w};
  endfunction

  // Stamps gen_cur into a just-inserted entry, giving the row actually written.
  function automatic row_t with_gen(input row_t r, input logic ins, input way_t w,
                                    input logic [GEN_W-1:0] g);
    row_t o;
    o = r;
    if (ins) o[w].gen = g;
    return o;
  endfunction

  // S4 result of an insert (A, F, U new half); the delta goes out even when the row is full.
  function automatic out_t do_insert(input op_t op, input logic side, input row_t row,
                                     input logic full, input way_t fway);
    out_t o;
    o              = '0;
    o.row          = row;
    o.dv           = 1'b1;
    o.gen_from_cur = 1'b1;
    o.d.mtype      = op.mtype;
    o.d.ts         = op.ts;
    o.d.ref_num    = op.key;
    o.d.side       = side;
    o.d.price      = op.price;
    o.d.in_table   = op.in_table;
    o.d.idx        = op.idx;
    o.d.add        = 1'b1;
    o.d.shares     = op.shares;
    if (full) begin
      // Our choice: the add still reaches the level book; the fault freezes trading anyway.
      o.fault = 1'b1;
      o.fcode = FC_HASH_FULL;
    end else begin
      // gen is stamped from gen_cur in S5, the cycle the delta is emitted (interfaces.md).
      o.row[fway] = '{valid: 1'b1, ref_num: op.key, price: op.price, shares: op.shares,
                      side: side, gen: '0, in_table: op.in_table, idx: op.idx};
      o.ins       = 1'b1;
      o.way       = fway;
      o.hit       = 1'b1;
      o.live      = 1'b1;
    end
    return o;
  endfunction

  // S4 result of a lookup op (E, C, X, D, U old half, setgen) on its row; a miss does nothing.
  function automatic out_t do_lookup(input op_t op, input row_t row, input logic hit,
                                     input way_t w);
    out_t        o;
    entry_t      e;
    logic [32:0] left;
    o          = '0;
    o.row      = row;
    e          = row[w];
    // A 33-bit subtract: bit 32 set means the message takes more shares than remain.
    left       = {1'b0, e.shares} - {1'b0, op.shares};
    if (!hit) return o;
    o.hit        = 1'b1;
    o.live       = 1'b1;
    o.way        = w;
    o.d.mtype    = op.mtype;
    o.d.ts       = op.ts;
    o.d.ref_num  = op.key;
    o.d.side     = e.side;
    o.d.price    = e.price;     // C also uses the stored resting price
    o.d.in_table = e.in_table;  // stored at insert: no price_to_idx here
    o.d.idx      = e.idx;
    o.d.gen      = e.gen;
    unique case (op.kind)
      OP_DEC: begin
        if (left[32]) begin
          // Our choice: no delta and the entry is left as it was; the fault is latched.
          o.fault = 1'b1;
          o.fcode = FC_NEGATIVE;
        end else begin
          o.dv            = 1'b1;
          o.d.shares      = op.shares;
          o.row[w].shares = left[31:0];
          // Our choice: X to 0 also deletes (the order has left the book), like E and C.
          if (left[31:0] == '0) begin
            o.row[w].valid = 1'b0;
            o.d.gone       = 1'b1;
            o.live         = 1'b0;
          end
        end
      end
      OP_DEL: begin
        o.dv           = 1'b1;
        o.d.shares     = e.shares;
        o.d.gone       = 1'b1;
        o.row[w].valid = 1'b0;
        o.live         = 1'b0;
      end
      default: o.row[w].gen = op.gen;   // OP_SETGEN
    endcase
    return o;
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */

  // ---------------------------------------------------------------------------------------
  // Reset sweep: URAM has no init, so write zeros to every row after rst
  // ---------------------------------------------------------------------------------------
  logic    sweeping;
  rowidx_t sweep_row;

  // Walks sweep_row over all rows once after reset.
  always_ff @(posedge clk) begin
    if (rst) begin
      sweeping  <= 1'b1;
      sweep_row <= '0;
    end else if (sweeping) begin
      sweep_row <= sweep_row + 1'b1;
      if (sweep_row == rowidx_t'(ROWS - 1)) sweeping <= 1'b0;
    end
  end

  // ---------------------------------------------------------------------------------------
  // Issue (S0)
  // ---------------------------------------------------------------------------------------
  logic        s0_v;
  op_t         s0_op;
  logic [63:0] u_new_ref;
  logic        u_pending;
  logic        iss_v;
  op_t         iss_op;

  // The U new-ref half takes the slot right after its old-ref half.
  assign u_pending = s0_v && s0_op.kind == OP_DEL && s0_op.mtype == "U";

  // Picks this cycle's operation: U second half, then setgen, then a message.
  always_comb begin
    iss_v        = 1'b0;
    iss_op       = '0;
    s_ready      = 1'b0;
    setgen_ready = 1'b0;
    if (!sweeping) begin
      if (u_pending) begin
        iss_v      = 1'b1;
        iss_op     = s0_op;
        iss_op.kind = OP_UNEW;
        iss_op.key = u_new_ref;
      end else begin
        setgen_ready = 1'b1;
        if (setgen_valid) begin
          iss_v  = 1'b1;
          iss_op = setgen_to_op(setgen_ref, setgen_gen);
        end else if (!hold) begin
          s_ready = 1'b1;
          iss_v   = s_valid && is_book(s_msg.mtype);
          iss_op  = msg_to_op(s_msg);
        end
      end
    end
  end

  // Registers the issued operation; a U also keeps its new ref for the next cycle.
  always_ff @(posedge clk) begin
    if (rst) s0_v <= 1'b0;
    else     s0_v <= iss_v;
    s0_op <= iss_op;
    if (s_valid && s_ready) u_new_ref <= s_msg.new_ref;
  end

  // ---------------------------------------------------------------------------------------
  // RAM and delay line (S1..S3)
  // ---------------------------------------------------------------------------------------
  (* ram_style = "ultra" *) logic [ROW_W-1:0] mem [0:ROWS-1];
  row_t    rd1, rd2, rd3;
  logic    mem_we;
  rowidx_t mem_waddr;
  row_t    mem_wdata;

  logic    s5_v;
  out_t    s5;
  rowidx_t s5_rowidx;
  row_t    s5_wdata;

  assign s5_wdata  = with_gen(s5.row, s5.ins, s5.way, gen_cur);
  assign mem_we    = sweeping || s5_v;
  assign mem_waddr = sweeping ? sweep_row : s5_rowidx;
  assign mem_wdata = sweeping ? '0 : s5_wdata;

  // One write port and one synchronous read port with RD_LAT - 1 output pipeline registers.
  always_ff @(posedge clk) begin
    if (mem_we) mem[mem_waddr] <= mem_wdata;
    rd1 <= mem[s0_op.key[HASH_ROWS_W-1:0]];
    rd2 <= rd1;
    rd3 <= rd2;
  end

  op_t al_in;
  logic s3_v;
  op_t  s3_op;

  // Adds the message price's table index; delay_align registers the multiply.
  always_comb begin
    al_in                    = s0_op;
    {al_in.in_table, al_in.idx} = price_to_idx(s0_op.price, OPEN_PRICE);
  end

  delay_align #(
    .WIDTH($bits(op_t)),
    .DEPTH(RD_LAT)
  ) u_delay_align (
    .clk,
    .rst,
    .in_valid (s0_v),
    .in_data  (al_in),
    .out_valid(s3_v),
    .out_data (s3_op)
  );

  // ---------------------------------------------------------------------------------------
  // S3: forwarding and tag compare
  // ---------------------------------------------------------------------------------------
  // Rows written in the last 3 cycles (h1 newest); the RAM read of the op in S3 missed them.
  logic    h1_v, h2_v, h3_v;
  rowidx_t h1_row, h2_row, h3_row;
  row_t    h1_data, h2_data, h3_data;

  row_t                 s3_row;
  logic [HASH_WAYS-1:0] s3_match;
  rowidx_t              s3_rowidx;

  assign s3_rowidx = s3_op.key[HASH_ROWS_W-1:0];

  // Replaces the stale RAM row with the newest pending/recent write, then compares tags.
  always_comb begin
    s3_row = rd3;
    if (h3_v && h3_row == s3_rowidx)       s3_row = h3_data;
    if (h2_v && h2_row == s3_rowidx)       s3_row = h2_data;
    if (h1_v && h1_row == s3_rowidx)       s3_row = h1_data;
    if (s5_v && s5_rowidx == s3_rowidx)    s3_row = s5_wdata;
    for (int i = 0; i < HASH_WAYS; i++)
      s3_match[i] = s3_row[i].valid && (s3_row[i].ref_num == s3_op.key);
  end

  // Keeps the last 3 written rows for forwarding.
  always_ff @(posedge clk) begin
    if (rst) begin
      h1_v <= 1'b0;
      h2_v <= 1'b0;
      h3_v <= 1'b0;
    end else begin
      h1_v <= s5_v;
      h2_v <= h1_v;
      h3_v <= h2_v;
    end
    h1_row  <= s5_rowidx;
    h1_data <= s5_wdata;
    h2_row  <= h1_row;
    h2_data <= h1_data;
    h3_row  <= h2_row;
    h3_data <= h2_data;
  end

  // ---------------------------------------------------------------------------------------
  // S4: modify
  // ---------------------------------------------------------------------------------------
  logic                 s4_v;
  op_t                  s4_op;
  row_t                 s4_row;      // row as of every write except the op one ahead
  logic [HASH_WAYS-1:0] s4_match;    // registered tag compare on s4_row
  logic                 s4_y1_row;   // the op one ahead (now in S5) writes the same row
  logic                 s4_y1_ref;   // ... and has the same ref

  // Registers the S3 compare results (the 64-bit compares are never used unregistered).
  always_ff @(posedge clk) begin
    if (rst) s4_v <= 1'b0;
    else     s4_v <= s3_v;
    s4_op     <= s3_op;
    s4_row    <= s3_row;
    s4_match  <= s3_match;
    s4_y1_row <= s4_v && (s4_op.key[HASH_ROWS_W-1:0] == s3_rowidx);
    s4_y1_ref <= s4_v && (s4_op.key == s3_op.key);
  end

  row_t                 row_c;
  logic [HASH_WAYS-1:0] match_c;
  logic                 full_c;
  way_t                 fway_c;
  out_t                 n5;

  // Applies the op one ahead, then the op itself, giving the next S5 contents.
  always_comb begin
    // The op one ahead only adds or removes its own ref, so other refs' matches still hold.
    // Its row (s5_wdata) carries the entry's stored {in_table, idx}, so a same-ref op one
    // behind reads them from row_c like every other field.
    row_c   = s4_y1_row ? s5_wdata : s4_row;
    match_c = s4_y1_ref ? (s5.live ? HASH_WAYS'(1) << s5.way : '0) : s4_match;
    {full_c, fway_c} = first_free(row_c);
    unique case (s4_op.kind)
      OP_INSERT: n5 = do_insert(s4_op, s4_op.side, row_c, full_c, fway_c);
      OP_UNEW: begin
        // S5 holds this U's old-ref half; our choice: if the old ref missed, U does nothing.
        if (s5.hit) n5 = do_insert(s4_op, s5.d.side, row_c, full_c, fway_c);
        else        n5 = do_lookup(s4_op, row_c, 1'b0, '0);
      end
      default: n5 = do_lookup(s4_op, row_c, |match_c, onehot_to_way(match_c));
    endcase
  end

  // ---------------------------------------------------------------------------------------
  // S5: output and write-back
  // ---------------------------------------------------------------------------------------
  logic s5_is_msg;

  // Registers the modify result; every op writes its (possibly unchanged) row back.
  always_ff @(posedge clk) begin
    if (rst) s5_v <= 1'b0;
    else     s5_v <= s4_v;
    s5        <= n5;
    s5_rowidx <= s4_op.key[HASH_ROWS_W-1:0];
    s5_is_msg <= s4_op.kind != OP_SETGEN;
  end

  // Drives the delta; an insert carries gen_cur of this very cycle, as written to the row.
  always_comb begin
    d = s5.d;
    if (s5.gen_from_cur) d.gen = gen_cur;
  end

  assign d_valid    = s5_v && s5.dv;
  assign fault_req  = s5_v && s5.fault;
  assign fault_code = fault_req ? s5.fcode : FC_NONE;

  // ---------------------------------------------------------------------------------------
  // pipe_empty: messages (not setgens) between issue and S5
  // ---------------------------------------------------------------------------------------
  logic [2:0] msgs_in_flight;   // at most 6 (S0..S5)
  logic       msg_in, msg_out;

  assign msg_in     = iss_v && iss_op.kind != OP_SETGEN;
  assign msg_out    = s5_v && s5_is_msg;
  assign pipe_empty = msgs_in_flight == '0;

  // Counts message operations inside the pipeline.
  always_ff @(posedge clk) begin
    if (rst) msgs_in_flight <= '0;
    else     msgs_in_flight <= msgs_in_flight + 3'(msg_in) - 3'(msg_out);
  end

endmodule
