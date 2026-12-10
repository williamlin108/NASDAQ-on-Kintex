`timescale 1ns / 1ps
/*
 * 4-way d-left UltraRAM order hash table with a 16-entry flip-flop Victim CAM
 * and 1-cycle write-to-read bucket bypass forwarding.
 *
 * Pipeline contract:
 *   - Stage 0 (s0_*): combinational lookup/allocation address generation into
 *     4 independent UltraRAM ways.
 *   - Stage 1 (s1_*): 1 clock cycle later, presents hit/payload/insertability
 *     and accepts a synchronous insert, update, or delete for s1_order_ref.
 */

module memoryHandler
  import hft_pkg::*;
#(
  parameter int unsigned HASH_IDX_W = 12,
  parameter int unsigned VCAM_DEPTH = 16
) (
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic                  s0_req_valid_i,
  input  logic [63:0]           s0_order_ref_i,
  output logic                  s1_hit_o,
  output side_e                 s1_side_o,
  output logic [PRICE_BITS-1:0] s1_price_idx_o,
  output logic [31:0]           s1_shares_o,
  output logic [GEN_BITS-1:0]   s1_gen_o,
  output logic                  s1_can_insert_o,
  input  logic                  s1_wr_en_i,
  input  logic                  s1_wr_delete_i,
  input  side_e                 s1_wr_side_i,
  input  logic [PRICE_BITS-1:0] s1_wr_price_idx_i,
  input  logic [31:0]           s1_wr_shares_i,
  input  logic [GEN_BITS-1:0]   s1_wr_gen_i
);

  localparam int unsigned EPOCH_W   = 16;
  localparam int unsigned WAY_DEPTH = (1 << HASH_IDX_W);
  localparam int unsigned VCAM_W    = $clog2(VCAM_DEPTH);

  typedef struct packed {
    logic                  valid;
    logic [EPOCH_W-1:0]    epoch;
    logic [63:0]           tag;
    side_e                 side;
    logic [PRICE_BITS-1:0] price_idx;
    logic [31:0]           shares;
    logic [GEN_BITS-1:0]   gen;
  } uram_entry_t;

  typedef struct packed {
    logic                  valid;
    logic [63:0]           tag;
    side_e                 side;
    logic [PRICE_BITS-1:0] price_idx;
    logic [31:0]           shares;
    logic [GEN_BITS-1:0]   gen;
  } vcam_entry_t;

  localparam int unsigned ENTRY_W = $bits(uram_entry_t);

  /* Reverse the bit order of a HASH_IDX_W-bit index vector. */
  function automatic logic [HASH_IDX_W-1:0] bitrev_idx(input logic [HASH_IDX_W-1:0] v);
    logic [HASH_IDX_W-1:0] r;
    for (int i = 0; i < HASH_IDX_W; i++) begin
      r[i] = v[HASH_IDX_W - 1 - i];
    end
    return r;
  endfunction

  /* Fold upper key bits [63:HASH_IDX_W] onto low bits [HASH_IDX_W-1:0] with prime stride. */
  function automatic logic [HASH_IDX_W-1:0] fold_key(
    input logic [63:0] key,
    input int unsigned stride,
    input int unsigned offset
  );
    logic [HASH_IDX_W-1:0] u;
    u = key[HASH_IDX_W-1:0];
    for (int b = HASH_IDX_W; b < 64; b++) begin
      u[((b * stride) + offset) % HASH_IDX_W] ^= key[b];
    end
    return u;
  endfunction

  /* Compute way-0 full-rank GF(2) bucket index over all 64 key bits. */
  function automatic logic [HASH_IDX_W-1:0] hash_way0(input logic [63:0] key);
    logic [HASH_IDX_W-1:0] u;
    logic [HASH_IDX_W-1:0] v;
    u = fold_key(key, 1, 0);
    v = u ^ (u >> 1);
    return v ^ (v << 1);
  endfunction

  /* Compute way-1 full-rank GF(2) bucket index using bit-reversed xorshift + constant. */
  function automatic logic [HASH_IDX_W-1:0] hash_way1(input logic [63:0] key);
    logic [HASH_IDX_W-1:0] u;
    logic [HASH_IDX_W-1:0] v;
    u = bitrev_idx(fold_key(key, 3, 1));
    v = u ^ (u >> 1);
    return (v ^ (v << 2)) ^ HASH_IDX_W'(16'h9E37);
  endfunction

  /* Compute way-2 full-rank GF(2) bucket index using transposed xorshift + constant. */
  function automatic logic [HASH_IDX_W-1:0] hash_way2(input logic [63:0] key);
    logic [HASH_IDX_W-1:0] u;
    logic [HASH_IDX_W-1:0] v;
    u = fold_key(key, 5, 2);
    v = u ^ (u << 1);
    return (v ^ (v >> 2)) ^ HASH_IDX_W'(16'hBF58);
  endfunction

  /* Compute way-3 full-rank GF(2) bucket index using bit-reversed transposed xorshift. */
  function automatic logic [HASH_IDX_W-1:0] hash_way3(input logic [63:0] key);
    logic [HASH_IDX_W-1:0] u;
    logic [HASH_IDX_W-1:0] v;
    u = bitrev_idx(fold_key(key, 7, 3));
    v = u ^ (u << 1);
    return (v ^ (v >> 1)) ^ HASH_IDX_W'(16'h94D0);
  endfunction

  /*
   * UltraRAM blocks cannot have array-wide resets. Instead, an epoch tag
   * increments on each reset deassertion so all prior URAM entries invalidate
   * in a single clock cycle without touching URAM inference.
   */
  logic [EPOCH_W-1:0] uram_epoch_q;
  logic               rst_was_low_q;
  logic [EPOCH_W-1:0] active_epoch;

  always_comb begin
    if (!rst_n) begin
      active_epoch = uram_epoch_q;
    end else if (rst_was_low_q) begin
      active_epoch = (uram_epoch_q == 16'hFFFF) ? 16'd1 : (uram_epoch_q + 16'd1);
    end else begin
      active_epoch = uram_epoch_q;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rst_was_low_q <= 1'b1;
    end else if (rst_was_low_q) begin
      rst_was_low_q <= 1'b0;
      uram_epoch_q  <= active_epoch;
    end
  end

  logic [HASH_IDX_W-1:0] s0_hash_idx       [HASH_WAYS];
  logic                  uram_rd_en        [HASH_WAYS];
  logic                  uram_wr_en        [HASH_WAYS];
  logic [HASH_IDX_W-1:0] uram_wr_addr      [HASH_WAYS];
  logic [ENTRY_W-1:0]    uram_wr_data      [HASH_WAYS];
  logic [ENTRY_W-1:0]    uram_rd_raw       [HASH_WAYS];

  logic                  s1_req_valid_q;
  logic [63:0]           s1_order_ref_q;
  logic [HASH_IDX_W-1:0] s1_hash_idx_q     [HASH_WAYS];
  logic                  s1_bypass_valid_q [HASH_WAYS];
  uram_entry_t           s1_bypass_entry_q [HASH_WAYS];

  vcam_entry_t           vcam_q            [VCAM_DEPTH];

  always_comb begin
    s0_hash_idx[0] = hash_way0(s0_order_ref_i);
    s0_hash_idx[1] = hash_way1(s0_order_ref_i);
    s0_hash_idx[2] = hash_way2(s0_order_ref_i);
    s0_hash_idx[3] = hash_way3(s0_order_ref_i);

    for (int w = 0; w < HASH_WAYS; w++) begin
      /* Suppress URAM read on same-bucket R/W collision; bypass_entry_q supplies new data. */
      uram_rd_en[w] = s0_req_valid_i && !(uram_wr_en[w] && (uram_wr_addr[w] == s0_hash_idx[w]));
    end
  end

  generate
    for (genvar gw = 0; gw < HASH_WAYS; gw++) begin : g_uram_ways
      (* ram_style = "ultra" *) logic [ENTRY_W-1:0] uram_mem [0:WAY_DEPTH-1];
      logic [ENTRY_W-1:0] rd_reg_q;

      always_ff @(posedge clk) begin
        if (uram_wr_en[gw]) begin
          uram_mem[uram_wr_addr[gw]] <= uram_wr_data[gw];
        end
        if (uram_rd_en[gw]) begin
          rd_reg_q <= uram_mem[s0_hash_idx[gw]];
        end
      end

      assign uram_rd_raw[gw] = rd_reg_q;
    end
  endgenerate

  /* Stage 0 -> Stage 1 pipeline registers and write-to-read bypass capture. */
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s1_req_valid_q <= 1'b0;
      s1_order_ref_q <= 64'd0;
      for (int w = 0; w < HASH_WAYS; w++) begin
        s1_hash_idx_q[w]     <= '0;
        s1_bypass_valid_q[w] <= 1'b0;
        s1_bypass_entry_q[w] <= '0;
      end
    end else begin
      s1_req_valid_q <= s0_req_valid_i;
      s1_order_ref_q <= s0_order_ref_i;
      for (int w = 0; w < HASH_WAYS; w++) begin
        s1_hash_idx_q[w] <= s0_hash_idx[w];
        if (s0_req_valid_i && uram_wr_en[w] && (uram_wr_addr[w] == s0_hash_idx[w])) begin
          s1_bypass_valid_q[w] <= 1'b1;
          s1_bypass_entry_q[w] <= uram_entry_t'(uram_wr_data[w]);
        end else begin
          s1_bypass_valid_q[w] <= 1'b0;
        end
      end
    end
  end

  /* Stage 1 hit detection, leftmost free-way selection, and Victim CAM scan. */
  uram_entry_t           s1_way_entry  [HASH_WAYS];
  logic [HASH_WAYS-1:0]  s1_way_occ;
  logic [HASH_WAYS-1:0]  s1_way_match;
  logic [VCAM_DEPTH-1:0] s1_vcam_match;

  logic                  way_hit;
  logic [1:0]            hit_way_idx;
  logic                  vcam_hit;
  logic [VCAM_W-1:0]     hit_vcam_idx;
  logic                  free_way_found;
  logic [1:0]            free_way_idx;
  logic                  free_vcam_found;
  logic [VCAM_W-1:0]     free_vcam_idx;

  always_comb begin
    for (int w = 0; w < HASH_WAYS; w++) begin
      s1_way_entry[w] = s1_bypass_valid_q[w] ? s1_bypass_entry_q[w] : uram_entry_t'(uram_rd_raw[w]);
      s1_way_occ[w]   = s1_way_entry[w].valid && (s1_way_entry[w].epoch == active_epoch);
      s1_way_match[w] = s1_way_occ[w] && (s1_way_entry[w].tag == s1_order_ref_q);
    end

    for (int v = 0; v < VCAM_DEPTH; v++) begin
      s1_vcam_match[v] = vcam_q[v].valid && (vcam_q[v].tag == s1_order_ref_q);
    end

    way_hit        = 1'b0;
    hit_way_idx    = 2'd0;
    free_way_found = 1'b0;
    free_way_idx   = 2'd0;
    for (int w = HASH_WAYS - 1; w >= 0; w--) begin
      if (s1_way_match[w]) begin
        way_hit     = 1'b1;
        hit_way_idx = 2'(w);
      end
      if (!s1_way_occ[w]) begin
        free_way_found = 1'b1;
        free_way_idx   = 2'(w);
      end
    end

    vcam_hit        = 1'b0;
    hit_vcam_idx    = '0;
    free_vcam_found = 1'b0;
    free_vcam_idx   = '0;
    for (int v = VCAM_DEPTH - 1; v >= 0; v--) begin
      if (s1_vcam_match[v]) begin
        vcam_hit     = 1'b1;
        hit_vcam_idx = VCAM_W'(v);
      end
      if (!vcam_q[v].valid) begin
        free_vcam_found = 1'b1;
        free_vcam_idx   = VCAM_W'(v);
      end
    end
    if (way_hit) begin
      vcam_hit = 1'b0;
    end

    s1_hit_o        = s1_req_valid_q && (way_hit || vcam_hit);
    s1_can_insert_o = s1_req_valid_q && (way_hit || vcam_hit || free_way_found || free_vcam_found);

    if (s1_req_valid_q && way_hit) begin
      s1_side_o      = s1_way_entry[hit_way_idx].side;
      s1_price_idx_o = s1_way_entry[hit_way_idx].price_idx;
      s1_shares_o    = s1_way_entry[hit_way_idx].shares;
      s1_gen_o       = s1_way_entry[hit_way_idx].gen;
    end else if (s1_req_valid_q && vcam_hit) begin
      s1_side_o      = vcam_q[hit_vcam_idx].side;
      s1_price_idx_o = vcam_q[hit_vcam_idx].price_idx;
      s1_shares_o    = vcam_q[hit_vcam_idx].shares;
      s1_gen_o       = vcam_q[hit_vcam_idx].gen;
    end else begin
      s1_side_o      = SIDE_BID;
      s1_price_idx_o = '0;
      s1_shares_o    = 32'd0;
      s1_gen_o       = '0;
    end
  end

  /* Stage 1 URAM write port control. */
  uram_entry_t s1_new_uram_entry;

  always_comb begin
    s1_new_uram_entry = '{
      valid:     !s1_wr_delete_i,
      epoch:     active_epoch,
      tag:       s1_order_ref_q,
      side:      s1_wr_side_i,
      price_idx: s1_wr_price_idx_i,
      shares:    s1_wr_shares_i,
      gen:       s1_wr_gen_i
    };

    for (int w = 0; w < HASH_WAYS; w++) begin
      uram_wr_en[w]   = 1'b0;
      uram_wr_addr[w] = s1_hash_idx_q[w];
      uram_wr_data[w] = s1_new_uram_entry;
    end

    if (rst_n && s1_req_valid_q && s1_wr_en_i) begin
      if (s1_wr_delete_i) begin
        if (way_hit) begin
          uram_wr_en[hit_way_idx]   = 1'b1;
          uram_wr_data[hit_way_idx] = '0;
        end
      end else begin
        if (way_hit) begin
          uram_wr_en[hit_way_idx] = 1'b1;
        end else if (!vcam_hit && free_way_found) begin
          uram_wr_en[free_way_idx] = 1'b1;
        end
      end
    end
  end

  /* Stage 1 Victim CAM flip-flop updates. */
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int v = 0; v < VCAM_DEPTH; v++) begin
        vcam_q[v] <= '0;
      end
    end else if (s1_req_valid_q && s1_wr_en_i) begin
      if (s1_wr_delete_i) begin
        if (!way_hit && vcam_hit) begin
          vcam_q[hit_vcam_idx].valid <= 1'b0;
        end
      end else begin
        if (!way_hit && vcam_hit) begin
          vcam_q[hit_vcam_idx] <= '{
            valid:     1'b1,
            tag:       s1_order_ref_q,
            side:      s1_wr_side_i,
            price_idx: s1_wr_price_idx_i,
            shares:    s1_wr_shares_i,
            gen:       s1_wr_gen_i
          };
        end else if (!way_hit && !vcam_hit && !free_way_found && free_vcam_found) begin
          vcam_q[free_vcam_idx] <= '{
            valid:     1'b1,
            tag:       s1_order_ref_q,
            side:      s1_wr_side_i,
            price_idx: s1_wr_price_idx_i,
            shares:    s1_wr_shares_i,
            gen:       s1_wr_gen_i
          };
        end
      end
    end
  end

endmodule
