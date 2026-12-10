`timescale 1ns / 1ps
/*
 * tb_queue_position: self-checking testbench for queue_position.
 *
 * The testbench plays the parts around the module:
 *   - a tiny order_hashmap model: tests queue messages (A, E, C, X, D or a raw delta); the
 *     model accepts one per cycle while hold is low, keeps it LAT cycles in a pipeline
 *     (pipe_empty), then emits its delta using a ref -> {side, idx, shares, gen, seq} book,
 *     stamping adds with gen_cur and applying setgen requests (optional back-pressure);
 *   - a level model: shares per side/idx absorbed at the clock edge that ends the delta's
 *     cycle, so q_shares shows the level before the current delta (interfaces.md);
 *   - the OUCH side (send_valid and OUCH_ACCEPTED events) and the core's fault latch.
 * The book's arrival sequence numbers give the true queue, so before/after/remaining, the
 * shadow before values in the mini array, the setgen list and the stored gens are all
 * checked against it. Every fault the module raises is provoked once.
 *
 * Inputs are driven at the negedge; test sequences act just after a posedge.
 */

module tb_queue_position;
  import tracker_pkg::*;

  localparam int LAT     = 3;     // hashmap pipeline depth in the model
  localparam int TIMEOUT = 300;   // ACK_TIMEOUT and CLAIM_TIMEOUT for this bench
  localparam logic       SB = 1'b1;
  localparam logic [IDX_W-1:0] PX = 10'd10;   // our price index in every scenario

  // ---------------------------------------------------------------------------
  // DUT signals
  // ---------------------------------------------------------------------------
  logic               clk;
  logic               rst = 1'b1;
  delta_t             d;
  logic               d_valid;
  logic               q_side;
  logic [IDX_W-1:0]   q_idx;
  logic [LEVEL_W-1:0] q_shares;
  logic               q_hit;
  logic               send_valid;
  logic               send_side;
  logic [IDX_W-1:0]   send_idx;
  logic [31:0]        send_shares;
  ouch_evt_t          evt;
  logic               evt_valid;
  logic [GEN_W-1:0]   gen_cur;
  logic               setgen_valid;
  logic [63:0]        setgen_ref;
  logic [GEN_W-1:0]   setgen_gen;
  logic               setgen_ready;
  logic               pipe_empty;
  logic               hold;
  logic               in_flight;
  logic               claimed;
  logic [31:0]        shares_before;
  logic [31:0]        shares_after;
  logic [31:0]        our_remaining;
  logic               fault;
  logic               fault_req;
  fault_code_e        fault_code;
  fault_code_e        fcode;          // latched like tracker_core does


  queue_position #(
      .ACK_TIMEOUT  (TIMEOUT),
      .CLAIM_TIMEOUT(TIMEOUT)
  ) dut (
      .clk(clk), .rst(rst), .d(d), .d_valid(d_valid), .q_side(q_side), .q_idx(q_idx),
      .q_shares(q_shares), .q_hit(q_hit), .send_valid(send_valid), .send_side(send_side),
      .send_idx(send_idx), .send_shares(send_shares), .evt(evt), .evt_valid(evt_valid),
      .gen_cur(gen_cur), .setgen_valid(setgen_valid), .setgen_ref(setgen_ref),
      .setgen_gen(setgen_gen), .setgen_ready(setgen_ready), .pipe_empty(pipe_empty),
      .hold(hold), .in_flight(in_flight), .claimed(claimed), .shares_before(shares_before),
      .shares_after(shares_after), .our_remaining(our_remaining), .fault(fault),
      .fault_req(fault_req), .fault_code(fault_code)
  );

  // ---------------------------------------------------------------------------
  // Check bookkeeping
  // ---------------------------------------------------------------------------
  int n_checks = 0;
  int n_fail   = 0;

  // Counts one check and reports it when it fails.
  function automatic void check(input bit ok, input string what);
    n_checks++;
    if (!ok) begin
      n_fail++;
      $display("  FAIL: %s (t=%0t)", what, $time);
    end
  endfunction

  // ---------------------------------------------------------------------------
  // Hashmap model, level model and stimulus state
  // ---------------------------------------------------------------------------
  localparam logic [2:0] M_A = 3'd0, M_E = 3'd1, M_C = 3'd2, M_X = 3'd3, M_D = 3'd4,
                         M_RAW = 3'd5;

  typedef struct packed {
    logic [2:0]       k;
    logic [63:0]      r;
    logic             side;
    logic [IDX_W-1:0] idx;
    logic [31:0]      shares;
    delta_t           raw;
  } msg_t;

  typedef struct packed {
    logic             side;
    logic [IDX_W-1:0] idx;
    logic [31:0]      shares;
    logic [GEN_W-1:0] gen;
    logic [31:0]      seq;
  } ord_t;

  ord_t        book [bit [63:0]];
  logic [31:0] seq_ctr;
  msg_t        msgq [$];
  msg_t        pipe_m [LAT];
  logic [LAT-1:0] pipe_v;
  logic [LEVEL_W-1:0] level [2][TABLE_TICKS];

  // Requests from the test sequence, consumed by the negedge driver / posedge models.
  bit          send_req;
  bit          ack_req;
  logic [63:0] ack_ref;
  bit          ack_on_add;          // fire the ack in the same cycle as this add's delta
  logic [63:0] ack_on_ref;
  bit          corrupt_req;
  bit          bp_en;               // setgen back-pressure
  logic [3:0]  bp_ctr;

  // What the test knows about our order and what the DUT should have captured.
  logic        my_side;
  logic [IDX_W-1:0] my_idx;
  logic [63:0] our_ref_tb;
  logic [31:0] our_seq;
  logic [63:0] cap_ref [$];          // adds at our price seen while in flight
  logic [31:0] cap_seq [$];
  logic [63:0] sg_ref  [$];          // setgen handshakes
  logic [GEN_W-1:0] sg_gen [$];

  // Coverage counters for the handshake paths.
  int hs_bad;                        // setgen while hold low or a delta on the wire
  int hold_deltas;                   // deltas delivered after hold rose (drain path)
  int sg_stalls;                     // setgen cycles with ready low

  assign q_shares = level[q_side][q_idx];
  assign q_hit    = 1'b1;

  // Builds the delta for one message from the book, updates the book and drives it.
  function automatic void emit(input msg_t m);
    delta_t x;
    ord_t   o;
    x = '0;
    if (m.k == M_RAW) begin
      x = m.raw;
    end else if (m.k == M_A) begin
      x.mtype = "A"; x.ref_num = m.r; x.side = m.side; x.idx = m.idx; x.in_table = 1'b1;
      x.add = 1'b1; x.shares = m.shares; x.gen = gen_cur;
      o.side = m.side; o.idx = m.idx; o.shares = m.shares; o.gen = gen_cur; o.seq = seq_ctr;
      book[m.r] = o;
      if (m.r == our_ref_tb) our_seq = seq_ctr;
      if (in_flight && !send_valid && m.side == my_side && m.idx == my_idx) begin
        cap_ref.push_back(m.r);
        cap_seq.push_back(seq_ctr);
      end
      seq_ctr++;
    end else begin
      if (!book.exists(m.r)) return;   // lookup miss: no delta
      o = book[m.r];
      x.ref_num = m.r; x.side = o.side; x.idx = o.idx; x.in_table = 1'b1; x.gen = o.gen;
      case (m.k)
        M_E:     x.mtype = "E";
        M_C:     x.mtype = "C";
        M_X:     x.mtype = "X";
        default: x.mtype = "D";
      endcase
      if (m.k == M_D) begin
        x.shares = o.shares;
        x.gone   = 1'b1;
        book.delete(m.r);
      end else begin
        x.shares = m.shares;
        o.shares = o.shares - m.shares;
        if (o.shares == 0) begin
          x.gone = 1'b1;
          book.delete(m.r);
        end else begin
          book[m.r] = o;
        end
      end
    end
    d       = x;
    d_valid = 1'b1;
    if (ack_on_add && x.add && x.ref_num == ack_on_ref) begin
      evt           = '0;
      evt.kind      = OUCH_ACCEPTED;
      evt.order_ref = ack_on_ref;
      evt_valid     = 1'b1;
      ack_on_add    = 1'b0;
    end
  endfunction

  // The models below are behavioural: the negedge driver must update its pipeline and the
  // DUT inputs at once, and the posedge monitors only touch testbench-private state (the
  // level array itself uses <= because the DUT reads it through q_shares).
  /* verilator lint_off BLKSEQ */

  // Drives the inputs each negedge: send/ack pulses, the hashmap pipeline and setgen_ready.
  always @(negedge clk) begin
    d_valid    = 1'b0;
    d          = '0;
    evt_valid  = 1'b0;
    send_valid = 1'b0;
    if (rst) begin
      pipe_v     = '0;
      pipe_empty = 1'b1;
    end else begin
      if (send_req) begin
        send_valid  = 1'b1;
        send_side   = my_side;
        send_idx    = my_idx;
        send_shares = 32'd100;
        send_req    = 1'b0;
      end
      if (ack_req) begin
        evt           = '0;
        evt.kind      = OUCH_ACCEPTED;
        evt.token     = 32'd1;
        evt.order_ref = ack_ref;
        evt_valid     = 1'b1;
        ack_req       = 1'b0;
      end
      if (pipe_v[LAT-1]) emit(pipe_m[LAT-1]);
      for (int i = LAT - 1; i > 0; i--) begin
        pipe_m[i] = pipe_m[i-1];
        pipe_v[i] = pipe_v[i-1];
      end
      pipe_v[0] = 1'b0;
      // The hashmap accepts no new message while hold is high.
      if (!hold && msgq.size() > 0) begin
        pipe_m[0] = msgq.pop_front();
        pipe_v[0] = 1'b1;
      end
      pipe_empty   = (pipe_v == '0);
      bp_ctr       = bp_ctr + 4'd1;
      setgen_ready = bp_en ? (bp_ctr[1:0] == 2'b11) : 1'b1;
    end
  end

  // Level model: absorbs each delta at the edge ending its cycle (plus a test corruption).
  always @(posedge clk) begin
    if (rst) begin
      for (int s = 0; s < 2; s++)
        for (int i = 0; i < TABLE_TICKS; i++) level[s][i] <= '0;
    end else begin
      if (d_valid && d.in_table) begin
        if (d.add) level[d.side][d.idx] <= level[d.side][d.idx] + LEVEL_W'(d.shares);
        else       level[d.side][d.idx] <= level[d.side][d.idx] - LEVEL_W'(d.shares);
      end
      if (corrupt_req) begin
        level[my_side][my_idx] <= level[my_side][my_idx] + LEVEL_W'(5);
        corrupt_req = 1'b0;
      end
    end
  end

  // Hashmap setgen port, the core's fault latch and the handshake monitors.
  always @(posedge clk) begin
    if (rst) begin
      fault <= 1'b0;
      fcode <= FC_NONE;
    end else begin
      if (fault_req && !fault) begin
        fault <= 1'b1;
        fcode <= fault_code;
      end
      if (setgen_valid && setgen_ready) begin
        sg_ref.push_back(setgen_ref);
        sg_gen.push_back(setgen_gen);
        if (book.exists(setgen_ref)) book[setgen_ref].gen = setgen_gen;
      end
      if (setgen_valid && (!hold || d_valid || !pipe_empty)) hs_bad++;
      if (setgen_valid && !setgen_ready) sg_stalls++;
      if (hold && d_valid) hold_deltas++;
    end
  end

  // Cycle-timeout guard.
  int cyc;
  always @(posedge clk) begin
    cyc++;
    if (cyc > 200000) $fatal(1, "FAIL tb_queue_position: cycle timeout");
  end
  /* verilator lint_on BLKSEQ */

  // ---------------------------------------------------------------------------
  // Test sequence helpers
  // ---------------------------------------------------------------------------

  // Waits n clock edges and steps just past the edge.
  task automatic tick(input int n);
    repeat (n) @(posedge clk);
    #1;
  endtask

  // Queues one message at the hashmap model input.
  task automatic push(input logic [2:0] k, input logic [63:0] r, input logic side,
                      input logic [IDX_W-1:0] idx, input logic [31:0] shares);
    msg_t m;
    m        = '0;
    m.k      = k;
    m.r      = r;
    m.side   = side;
    m.idx    = idx;
    m.shares = shares;
    msgq.push_back(m);
  endtask

  // Queues an add at our side and price.
  task automatic add(input logic [63:0] r, input logic [31:0] shares);
    push(M_A, r, SB, PX, shares);
  endtask

  // Queues a raw minus delta that bypasses the book (for the negative checks).
  task automatic raw_minus(input logic [63:0] r, input logic [31:0] shares,
                           input logic [GEN_W-1:0] gen);
    msg_t m;
    m = '0;
    m.k = M_RAW;
    m.raw.mtype = "X"; m.raw.ref_num = r; m.raw.side = SB; m.raw.idx = PX;
    m.raw.in_table = 1'b1; m.raw.add = 1'b0; m.raw.shares = shares; m.raw.gen = gen;
    msgq.push_back(m);
  endtask

  // Waits until the message queue, the pipeline, hold and the walk have been quiet a while.
  task automatic quiet();
    int calm;
    calm = 0;
    while (calm < 6) begin
      tick(1);
      if (msgq.size() == 0 && pipe_v == '0 && !hold && !setgen_valid) calm++;
      else calm = 0;
    end
  endtask

  // Sends a new order at our price (the decision module's send pulse).
  task automatic send(input logic [63:0] ours);
    my_side    = SB;
    my_idx     = PX;
    our_ref_tb = ours;
    our_seq    = '1;
    cap_ref.delete();
    cap_seq.delete();
    sg_ref.delete();
    sg_gen.delete();
    send_req = 1'b1;
    tick(1);
  endtask

  // Pulses OUCH_ACCEPTED with exchange ref r.
  task automatic ack(input logic [63:0] r);
    ack_ref = r;
    ack_req = 1'b1;
    tick(1);
  endtask

  // Resets the DUT and every model.
  task automatic do_reset();
    rst = 1'b1;
    msgq.delete();
    book.delete();
    seq_ctr     = 32'd1;
    send_req    = 1'b0;
    ack_req     = 1'b0;
    ack_on_add  = 1'b0;
    corrupt_req = 1'b0;
    bp_en       = 1'b0;
    tick(3);
    rst = 1'b0;
    tick(1);
  endtask

  // Sums the shares of live orders at our price that arrived before (or after) seq s.
  function automatic logic [31:0] truth_sum(input logic [31:0] s, input bit ahead);
    logic [31:0] sum;
    sum = '0;
    foreach (book[r]) begin
      if (book[r].side == my_side && book[r].idx == my_idx) begin
        if (ahead && book[r].seq < s) sum += book[r].shares;
        if (!ahead && book[r].seq > s) sum += book[r].shares;
      end
    end
    return sum;
  endfunction

  // Checks the live counters against the book and the queue identity against the level.
  task automatic check_live(input string tag);
    logic [31:0] eb, ea, eo;
    eb = truth_sum(our_seq, 1'b1);
    ea = truth_sum(our_seq, 1'b0);
    eo = book.exists(our_ref_tb) ? book[our_ref_tb].shares : 32'd0;
    check(claimed && !in_flight, {tag, ": claimed"});
    check(shares_before == eb, $sformatf("%s: before %0d exp %0d", tag, shares_before, eb));
    check(shares_after == ea, $sformatf("%s: after %0d exp %0d", tag, shares_after, ea));
    check(our_remaining == eo, $sformatf("%s: ours %0d exp %0d", tag, our_remaining, eo));
    check(32'(level[my_side][my_idx]) == eb + ea + eo, {tag, ": level identity"});
    check(!fault, {tag, ": no fault"});
  endtask

  // Checks every mini array entry's ref, shares and shadow before value against the book.
  task automatic check_shadow(input string tag);
    logic [31:0] es;
    check(32'(dut.mini_count) == 32'(cap_ref.size()), {tag, ": mini array count"});
    for (int j = 0; j < cap_ref.size(); j++) begin
      es = book.exists(cap_ref[j]) ? book[cap_ref[j]].shares : 32'd0;
      check(dut.mini_ref[j] == cap_ref[j], $sformatf("%s: entry %0d ref", tag, j));
      check(dut.mini_shares[j] == es, $sformatf("%s: entry %0d shares %0d exp %0d", tag, j,
                                                 dut.mini_shares[j], es));
      check(dut.mini_before[j] == truth_sum(cap_seq[j], 1'b1),
            $sformatf("%s: entry %0d before %0d exp %0d", tag, j, dut.mini_before[j],
                      truth_sum(cap_seq[j], 1'b1)));
    end
  endtask

  // Checks the setgen list is exactly the captured entries behind ours, with the new gen.
  task automatic check_setgen(input string tag);
    int k;
    k = -1;
    for (int j = 0; j < cap_ref.size(); j++) if (cap_ref[j] == our_ref_tb) k = j;
    check(k >= 0, {tag, ": our add was captured"});
    check(sg_ref.size() == cap_ref.size() - k - 1,
          $sformatf("%s: %0d setgen requests, exp %0d", tag, sg_ref.size(),
                    cap_ref.size() - k - 1));
    for (int j = 0; j < sg_ref.size() && k + 1 + j < cap_ref.size(); j++) begin
      check(sg_ref[j] == cap_ref[k+1+j], $sformatf("%s: setgen %0d ref", tag, j));
      check(sg_gen[j] == gen_cur, $sformatf("%s: setgen %0d gen", tag, j));
    end
  endtask

  // Checks the gen rule on the book: at our price, behind us <=> gen == gen_cur.
  task automatic check_gens(input string tag);
    foreach (book[r]) begin
      if (book[r].side == my_side && book[r].idx == my_idx && r != our_ref_tb) begin
        check((book[r].seq > our_seq) == (book[r].gen == gen_cur),
              $sformatf("%s: gen of ref %0d", tag, r));
      end
    end
  endtask

  // Checks that the latched fault code is the expected one and the module went quiet.
  task automatic expect_fault(input fault_code_e code, input string tag);
    int waited;
    waited = 0;
    while (!fault && waited < 2 * TIMEOUT) begin
      tick(1);
      waited++;
    end
    tick(2);
    check(fault, {tag, ": fault raised"});
    check(fcode == code, $sformatf("%s: fault code %0d exp %0d", tag, fcode, code));
    check(!hold && !claimed && !in_flight, {tag, ": module quiet after fault"});
  endtask

  // ---------------------------------------------------------------------------
  // Scenarios
  // ---------------------------------------------------------------------------

  // Add arrives first; orders ahead and behind cancel and execute; partial fill, then gone.
  task automatic scenario_add_first();
    do_reset();
    check(gen_cur == 16'd1, "gen_cur starts at 1");
    add(101, 100);
    add(102, 200);
    push(M_A, 150, SB, PX + 1, 500);   // other price: ignored
    push(M_A, 151, ~SB, PX, 40);       // other side: ignored
    quiet();
    send(1000);
    tick(2);
    check(in_flight && !claimed, "add-first: in flight after send");
    add(103, 50);
    add(1000, 100);                    // ours
    add(104, 30);
    push(M_X, 104, 0, 0, 10);          // X one cycle after its A
    push(M_X, 101, 0, 0, 30);          // older order: every entry's before drops
    push(M_D, 103, 0, 0, 0);           // entry 0: entries behind it drop
    push(M_E, 102, 0, 0, 50);          // older order executes
    add(106, 70);                      // add right after a minus
    push(M_A, 152, SB, PX + 1, 10);
    push(M_X, 150, 0, 0, 100);
    quiet();
    check(in_flight && !claimed, "add-first: still in flight before ack");
    check_shadow("add-first shadow");
    bp_en = 1'b1;
    ack(1000);
    quiet();
    bp_en = 1'b0;
    check(gen_cur == 16'd2, "add-first: gen_cur incremented on claim");
    check_live("add-first claim");
    check_setgen("add-first setgen");
    check_gens("add-first gens");
    // Live updates: add behind, cancel behind, executions and delete ahead.
    add(107, 20);
    push(M_X, 106, 0, 0, 20);
    push(M_E, 102, 0, 0, 100);
    push(M_D, 101, 0, 0, 0);
    push(M_A, 153, ~SB, PX, 60);
    push(M_E, 151, 0, 0, 10);
    quiet();
    check_live("add-first live updates");
    check_gens("add-first gens live");
    push(M_E, 1000, 0, 0, 40);         // our partial fill
    quiet();
    check_live("add-first partial fill");
    check(our_remaining == 32'd60, "add-first: 60 remaining");
    push(M_E, 102, 0, 0, 50);          // last order ahead executes
    quiet();
    check_live("add-first front reached");
    check(shares_before == 32'd0, "add-first: nothing ahead");
    push(M_E, 1000, 0, 0, 60);         // our fill completes
    quiet();
    check(!claimed && !in_flight, "add-first: order gone -> idle");
    check(shares_before == 0 && shares_after == 0 && our_remaining == 0,
          "add-first: counters cleared");
    check(!fault, "add-first: no fault");
  endtask

  // Ack arrives first; adds still in the hashmap pipeline when hold rises get captured.
  task automatic scenario_ack_first();
    send(2000);
    ack(2000);
    tick(3);
    add(201, 25);
    add(2000, 100);
    add(202, 15);
    add(203, 35);
    add(204, 45);
    push(M_D, 201, 0, 0, 0);
    push(M_X, 107, 0, 0, 5);
    add(205, 55);
    quiet();
    check(gen_cur == 16'd3, "ack-first: gen_cur incremented");
    check_live("ack-first claim");
    check_setgen("ack-first setgen");
    check_gens("ack-first gens");
    push(M_X, 203, 0, 0, 5);           // behind (setgen'd)
    push(M_X, 205, 0, 0, 5);           // behind (setgen'd or stamped live)
    push(M_E, 104, 0, 0, 20);          // ahead (old gen)
    push(M_C, 106, 0, 0, 50);          // ahead, C
    quiet();
    check_live("ack-first live updates");
  endtask

  // Re-send while live (choice: restart); ack in the same cycle as our add's delta.
  task automatic scenario_restart_same_cycle_ack();
    send(3000);
    check(in_flight && !claimed, "restart: send while live restarts");
    ack_on_ref = 3000;
    ack_on_add = 1'b1;
    add(300, 10);
    add(3000, 100);
    push(M_D, 2000, 0, 0, 0);          // the old order leaves: it was ahead of everything
    add(301, 20);
    quiet();
    check(gen_cur == 16'd4, "restart: gen_cur incremented");
    check_live("restart claim");
    check_setgen("restart setgen");
    check_gens("restart gens");
    push(M_D, 3000, 0, 0, 0);
    quiet();
    check(!claimed && !in_flight, "restart: delete of ours -> idle");
    check(!fault, "restart: no fault");
  endtask

  // Choice: our order is gone before the claim completes -> no position, back to idle.
  task automatic scenario_gone_before_claim();
    send(4000);
    add(4000, 100);
    add(401, 10);
    push(M_D, 4000, 0, 0, 0);
    quiet();
    ack(4000);
    quiet();
    check(!claimed && !in_flight && !hold, "gone-early: idle without a position");
    check(gen_cur == 16'd4, "gone-early: gen_cur unchanged");
    check(!fault, "gone-early: no fault");
  endtask

  // Builds a live position: 100 ahead (ref 101), ours 5000 x 100, 50 behind (ref 5001).
  task automatic setup_live();
    do_reset();
    add(101, 100);
    quiet();
    send(5000);
    add(5000, 100);
    add(5001, 50);
    quiet();
    ack(5000);
    quiet();
    check_live("setup live");
  endtask

  // Raises each fault the module owns once.
  task automatic scenario_faults();
    do_reset();
    send(6000);
    for (int i = 0; i < MINI_N + 1; i++) add(64'(600 + i), 1);
    expect_fault(FC_MINI_OVERFLOW, "overflow");

    do_reset();
    send(6001);
    expect_fault(FC_ACK_TIMEOUT, "ack timeout");

    do_reset();
    send(6002);
    ack(6002);
    check(in_flight && !fault, "claim timeout: waiting for our add");
    expect_fault(FC_CLAIM_TIMEOUT, "claim timeout");

    setup_live();
    push(M_E, 5001, 0, 0, 10);         // execution behind us
    expect_fault(FC_EXEC_BEHIND, "exec behind");

    setup_live();
    raw_minus(777, 1000, 16'd0);       // more than is ahead of us
    expect_fault(FC_NEGATIVE, "negative live");

    do_reset();
    add(101, 100);
    quiet();
    send(6003);
    add(6003, 100);
    raw_minus(778, 500, 16'd1);        // shadow before would go below 0
    expect_fault(FC_NEGATIVE, "negative shadow");

    setup_live();
    corrupt_req = 1'b1;                // level changes with no delta
    expect_fault(FC_QUEUE_IDENTITY, "queue identity");
  endtask

  // Clock generator.
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // Runs every scenario and prints the verdict.
  initial begin
    hs_bad       = 0;
    hold_deltas  = 0;
    sg_stalls    = 0;
    cyc          = 0;
    d            = '0;
    d_valid      = 1'b0;
    send_valid   = 1'b0;
    send_side    = 1'b0;
    send_idx     = '0;
    send_shares  = '0;
    evt          = '0;
    evt_valid    = 1'b0;
    setgen_ready = 1'b1;
    pipe_empty   = 1'b1;
    bp_ctr       = '0;
    my_side      = SB;
    my_idx       = PX;
    our_ref_tb   = '0;
    our_seq      = '1;

    scenario_add_first();
    scenario_ack_first();
    scenario_restart_same_cycle_ack();
    scenario_gone_before_claim();
    scenario_faults();

    check(hs_bad == 0, "setgen only while hold is high and the stream is quiet");
    check(hold_deltas > 0, "deltas drained after hold rose");
    check(sg_stalls > 0, "setgen back-pressure exercised");

    if (n_fail == 0) begin
      $display("PASS tb_queue_position: %0d checks", n_checks);
      $finish;
    end else begin
      $display("FAIL tb_queue_position: %0d of %0d checks failed", n_fail, n_checks);
      $fatal(1);
    end
  end

endmodule
