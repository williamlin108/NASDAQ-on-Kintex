`timescale 1ns / 1ps
/*
 * tracker_core: wiring of the one-stock ITCH queue-position and volume tracker.
 *
 * Pure wiring per docs/interfaces.md and the handoff's block overview / datapath diagram:
 *
 *   message stream -> itch_parser -> order_hashmap (contains delay_align) -> deltas
 *                                         |                                 -> level_book
 *                                         |                                 -> queue_position
 *                                         +-> volume_tracker (snoops msg fire)
 *                                         +-> decision       (snoops msg fire)
 *   level_book + queue_position -> spread_logger
 *
 * The only logic here is:
 *   - hold OR: order_hashmap.hold = level_book.hold | queue_position.hold
 *   - the global fault latch: the first fault_req (any module or ext_fault_req from the
 *     front end) sets fault and fault_code, held until rst
 *   - the spread logger timestamp: ts of the last decoded message accepted by the hashmap
 *
 * Debug outputs (dbg_*) exist for the board's ILA; they are plain copies of internal
 * signals. A few internal nets (in_flight, our_remaining, acc, ask_shares, our_locate,
 * locate_valid) have no port: the testbenches read them hierarchically.
 */

module tracker_core
  import tracker_pkg::*;
#(
    parameter logic [63:0] SYMBOL         = "AAPL    ",
    parameter logic [31:0] OPEN_PRICE     = 32'd2_000_000,   // $200.00
    parameter int          EDGE_TICKS     = 4,
    parameter int          ACK_TIMEOUT    = 100000,
    parameter int          CLAIM_TIMEOUT  = 100000,
    parameter int          INTERVAL_SHIFT = 20,
    parameter bit          COUNT_Q        = 1'b0,
    parameter logic [31:0] ORDER_SHARES   = 100,
    parameter logic [31:0] FILL_K         = 4,
    parameter logic [32:0] DERIV_DROP     = 1000,
    parameter logic [47:0] CLOSE_GUARD_TS = 48'd57000000000000
) (
    input  logic        clk,
    input  logic        rst,
    // message stream into itch_parser (one ITCH message per tlast)
    input  logic [63:0] s_tdata,
    input  logic [7:0]  s_tkeep,
    input  logic        s_tlast,
    input  logic        s_tvalid,
    output logic        s_tready,
    // front-end faults (CRC, overrun, sequence gap)
    input  logic        ext_fault_req,
    input  fault_code_e ext_fault_code,
    // trading switch (VIO in hardware)
    input  logic        trade_enable,
    // OUCH
    output order_req_t  req,
    output logic        req_valid,
    input  ouch_evt_t   evt,
    input  logic        evt_valid,
    // spread log
    output log_rec_t    log_rec,
    output logic        log_valid,
    // global fault
    output logic        fault,
    output fault_code_e fault_code,
    // debug (ILA); names agreed with main.sv (board)
    output logic               dbg_bid_valid,
    output logic [31:0]        dbg_bid_price,
    output logic               dbg_ask_valid,
    output logic [31:0]        dbg_ask_price,
    output logic [31:0]        dbg_shares_before,
    output logic [31:0]        dbg_shares_after,
    output logic [2:0]         dbg_state,
    output logic [31:0]        dbg_position,
    output logic [31:0]        dbg_last,
    output logic signed [32:0] dbg_deriv
);

  // ---------------------------------------------------------------------------
  // Internal nets
  // ---------------------------------------------------------------------------

  // itch_parser -> order_hashmap (snooped by volume_tracker and decision)
  itch_msg_t msg;
  logic      msg_valid;
  logic      msg_ready;
  logic      msg_fire;

  // order_hashmap -> level_book / queue_position
  delta_t    d;
  logic      d_valid;
  logic      pipe_empty;
  logic      hm_hold;

  // queue_position <-> order_hashmap
  logic [GEN_W-1:0] gen_cur;
  logic             setgen_valid;
  logic [63:0]      setgen_ref;
  logic [GEN_W-1:0] setgen_gen;
  logic             setgen_ready;

  // level_book outputs
  logic               lb_hold;
  logic               bid_valid;
  logic [31:0]        bid_price;
  logic [IDX_W-1:0]   bid_idx;
  logic [LEVEL_W-1:0] bid_shares;
  logic               ask_valid;
  logic [31:0]        ask_price;
  logic [IDX_W-1:0]   ask_idx;
  /* verilator lint_off UNUSEDSIGNAL */  // testbench-only probe
  logic [LEVEL_W-1:0] ask_shares;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [LEVEL_W-1:0] q_shares;
  logic               q_hit;

  // queue_position outputs
  logic               q_side;
  logic [IDX_W-1:0]   q_idx;
  logic               qp_hold;
  // Read only by testbenches (hierarchically), so unused inside the design.
  /* verilator lint_off UNUSEDSIGNAL */
  logic               in_flight;
  logic               claimed;
  logic [31:0]        shares_before;
  logic [31:0]        shares_after;
  logic [31:0]        our_remaining;
  /* verilator lint_on UNUSEDSIGNAL */

  // decision outputs
  logic               send_valid;
  logic               send_side;
  logic [IDX_W-1:0]   send_idx;
  logic [31:0]        send_shares;
  logic               trade_window;
  logic [2:0]         state;
  logic [31:0]        position;

  // volume_tracker outputs
  /* verilator lint_off UNUSEDSIGNAL */  // testbench-only probe
  logic [31:0]        acc;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [31:0]        last;
  logic signed [32:0] deriv;

  // itch_parser locate
  /* verilator lint_off UNUSEDSIGNAL */  // testbench-only probes
  logic [15:0]        our_locate;
  logic               locate_valid;
  /* verilator lint_on UNUSEDSIGNAL */

  // fault requests
  logic        hm_fault_req, lb_fault_req, qp_fault_req;
  fault_code_e hm_fault_code, lb_fault_code, qp_fault_code;

  // latest message timestamp for the spread logger
  logic [47:0] last_ts;

  assign msg_fire = msg_valid && msg_ready;
  assign hm_hold  = lb_hold | qp_hold;

  // ---------------------------------------------------------------------------
  // Datapath
  // ---------------------------------------------------------------------------

  itch_parser #(
      .SYMBOL(SYMBOL)
  ) u_itch_parser (
      .clk         (clk),
      .rst         (rst),
      .s_tdata     (s_tdata),
      .s_tkeep     (s_tkeep),
      .s_tlast     (s_tlast),
      .s_tvalid    (s_tvalid),
      .s_tready    (s_tready),
      .m_msg       (msg),
      .m_valid     (msg_valid),
      .m_ready     (msg_ready),
      .our_locate  (our_locate),
      .locate_valid(locate_valid)
  );

  order_hashmap #(
      .OPEN_PRICE(OPEN_PRICE)
  ) u_order_hashmap (
      .clk         (clk),
      .rst         (rst),
      .s_msg       (msg),
      .s_valid     (msg_valid),
      .s_ready     (msg_ready),
      .hold        (hm_hold),
      .gen_cur     (gen_cur),
      .setgen_valid(setgen_valid),
      .setgen_ref  (setgen_ref),
      .setgen_gen  (setgen_gen),
      .setgen_ready(setgen_ready),
      .d           (d),
      .d_valid     (d_valid),
      .pipe_empty  (pipe_empty),
      .fault_req   (hm_fault_req),
      .fault_code  (hm_fault_code)
  );

  level_book #(
      .OPEN_PRICE(OPEN_PRICE),
      .EDGE_TICKS(EDGE_TICKS)
  ) u_level_book (
      .clk         (clk),
      .rst         (rst),
      .d           (d),
      .d_valid     (d_valid),
      .pipe_empty  (pipe_empty),
      .hold        (lb_hold),
      .trade_window(trade_window),
      .bid_valid   (bid_valid),
      .bid_price   (bid_price),
      .bid_idx     (bid_idx),
      .bid_shares  (bid_shares),
      .ask_valid   (ask_valid),
      .ask_price   (ask_price),
      .ask_idx     (ask_idx),
      .ask_shares  (ask_shares),
      .q_side      (q_side),
      .q_idx       (q_idx),
      .q_shares    (q_shares),
      .q_hit       (q_hit),
      .fault_req   (lb_fault_req),
      .fault_code  (lb_fault_code)
  );

  queue_position #(
      .ACK_TIMEOUT  (ACK_TIMEOUT),
      .CLAIM_TIMEOUT(CLAIM_TIMEOUT)
  ) u_queue_position (
      .clk          (clk),
      .rst          (rst),
      .d            (d),
      .d_valid      (d_valid),
      .q_side       (q_side),
      .q_idx        (q_idx),
      .q_shares     (q_shares),
      .q_hit        (q_hit),
      .send_valid   (send_valid),
      .send_side    (send_side),
      .send_idx     (send_idx),
      .send_shares  (send_shares),
      .evt          (evt),
      .evt_valid    (evt_valid),
      .gen_cur      (gen_cur),
      .setgen_valid (setgen_valid),
      .setgen_ref   (setgen_ref),
      .setgen_gen   (setgen_gen),
      .setgen_ready (setgen_ready),
      .pipe_empty   (pipe_empty),
      .hold         (qp_hold),
      .in_flight    (in_flight),
      .claimed      (claimed),
      .shares_before(shares_before),
      .shares_after (shares_after),
      .our_remaining(our_remaining),
      .fault        (fault),
      .fault_req    (qp_fault_req),
      .fault_code   (qp_fault_code)
  );

  volume_tracker #(
      .INTERVAL_SHIFT(INTERVAL_SHIFT),
      .COUNT_Q       (COUNT_Q)
  ) u_volume_tracker (
      .clk     (clk),
      .rst     (rst),
      .msg     (msg),
      .msg_fire(msg_fire),
      .acc     (acc),
      .last    (last),
      .deriv   (deriv)
  );

  decision #(
      .ORDER_SHARES  (ORDER_SHARES),
      .FILL_K        (FILL_K),
      .DERIV_DROP    (DERIV_DROP),
      .CLOSE_GUARD_TS(CLOSE_GUARD_TS)
  ) u_decision (
      .clk          (clk),
      .rst          (rst),
      .msg          (msg),
      .msg_fire     (msg_fire),
      .trade_enable (trade_enable),
      .fault        (fault),
      .bid_valid    (bid_valid),
      .bid_price    (bid_price),
      .bid_idx      (bid_idx),
      .bid_shares   (bid_shares),
      .ask_valid    (ask_valid),
      .ask_price    (ask_price),
      .ask_idx      (ask_idx),
      .claimed      (claimed),
      .shares_before(shares_before),
      .last         (last),
      .deriv        (deriv),
      .evt          (evt),
      .evt_valid    (evt_valid),
      .req          (req),
      .req_valid    (req_valid),
      .send_valid   (send_valid),
      .send_side    (send_side),
      .send_idx     (send_idx),
      .send_shares  (send_shares),
      .trade_window (trade_window),
      .state        (state),
      .position     (position)
  );

  spread_logger u_spread_logger (
      .clk          (clk),
      .rst          (rst),
      .fault        (fault),
      .ts           (last_ts),
      .bid_valid    (bid_valid),
      .bid_price    (bid_price),
      .ask_valid    (ask_valid),
      .ask_price    (ask_price),
      .shares_before(shares_before),
      .shares_after (shares_after),
      .rec          (log_rec),
      .rec_valid    (log_valid)
  );

  // ---------------------------------------------------------------------------
  // Glue
  // ---------------------------------------------------------------------------

  // Remembers the timestamp of the last message accepted, for the spread log records.
  always_ff @(posedge clk) begin
    if (rst) last_ts <= '0;
    else if (msg_fire) last_ts <= msg.ts;
  end

  // Latches the first fault request until reset. Our choice where the doc is silent: if
  // several modules raise a fault in the same cycle, the front end wins, then the
  // hashmap, the level book and queue_position (upstream first).
  always_ff @(posedge clk) begin
    if (rst) begin
      fault      <= 1'b0;
      fault_code <= FC_NONE;
    end else if (!fault) begin
      if (ext_fault_req) begin
        fault      <= 1'b1;
        fault_code <= ext_fault_code;
      end else if (hm_fault_req) begin
        fault      <= 1'b1;
        fault_code <= hm_fault_code;
      end else if (lb_fault_req) begin
        fault      <= 1'b1;
        fault_code <= lb_fault_code;
      end else if (qp_fault_req) begin
        fault      <= 1'b1;
        fault_code <= qp_fault_code;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Debug copies for the ILA
  // ---------------------------------------------------------------------------
  assign dbg_bid_valid     = bid_valid;
  assign dbg_bid_price     = bid_price;
  assign dbg_ask_valid     = ask_valid;
  assign dbg_ask_price     = ask_price;
  assign dbg_shares_before = shares_before;
  assign dbg_shares_after  = shares_after;
  assign dbg_state         = state;
  assign dbg_position      = position;
  assign dbg_last          = last;
  assign dbg_deriv         = deriv;

endmodule
