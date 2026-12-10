`timescale 1ns / 1ps
/*
 * tb_order_hashmap: self-checking testbench for order_hashmap (and delay_align inside it).
 *
 * A reference model (associative arrays keyed by order ref, plus a per-row count) is
 * updated whenever the DUT accepts a message or a setgen, and queues the expected
 * delta/fault events in order. Every delta and fault the DUT emits is compared with the
 * head of that queue. Insert deltas must carry gen_cur of the cycle they come out in;
 * the model remembers that value (by tag) and expects it on later deltas of that order.
 *
 * Directed tests: reset sweep (garbage preloaded into the RAM), back-to-back same-ref ops
 * at every spacing 0..6, stored table index for prices outside/at the table edges (and U
 * moving an order out of and into the table) at every spacing, full fills, X to 0, FC_NEGATIVE, row collisions up to 4 and a 5th
 * (FC_HASH_FULL), U chains (incl. same-row and full-row new refs), misses, non-book types,
 * setgen priority and forwarding, gen_cur stamping, hold/pipe_empty, a second reset.
 * Then a long randomised run with gaps, setgens, gen_cur changes and hold episodes.
 * Inputs are driven at the falling edge and sampled 1 ns later, so there are no races.
 */
// Testbench helpers take whole refs/structs and use only some bits of them.
/* verilator lint_off UNUSEDSIGNAL */
module tb_order_hashmap;
  import tracker_pkg::*;

  localparam logic [31:0] OPEN       = 32'd2_000_000;
  localparam int          ROWS       = 1 << HASH_ROWS_W;
  localparam int          TIMEOUT    = 400000;  // cycle guard for the whole run
  localparam int          HOLD_DRAIN = 8;       // hold cycles after which pipe_empty must be 1
  localparam int          RAND_CYCLES = 40000;
  localparam int          NPOOL      = 16;      // rows the random test crowds orders into

  logic             clk;
  logic             rst = 1'b1;
  itch_msg_t        s_msg = '0;
  logic             s_valid = 1'b0;
  logic             s_ready;
  logic             hold = 1'b0;
  logic [GEN_W-1:0] gen_cur = 16'd1;
  logic             setgen_valid = 1'b0;
  logic [63:0]      setgen_ref = '0;
  logic [GEN_W-1:0] setgen_gen = '0;
  logic             setgen_ready;
  delta_t           d;
  logic             d_valid;
  logic             pipe_empty;
  logic             fault_req;
  fault_code_e      fault_code;

  order_hashmap #(.OPEN_PRICE(OPEN)) dut (.*);

  // 100 MHz is arbitrary; only cycle order matters.
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // ---------------------------------------------------------------------------------------
  // Reference model
  // ---------------------------------------------------------------------------------------
  typedef struct {
    logic [31:0]      price;
    logic [31:0]      shares;
    logic             side;
    int               gtag;   // >= 0: gen is what its insert delta carried; < 0: use gen
    logic [GEN_W-1:0] gen;
  } ment_t;

  typedef struct {
    bit          has_d;
    delta_t      d;       // expected delta; gen resolved when it comes out
    bit          ins;     // insert: d.gen must equal gen_cur in its cycle
    int          gtag;    // insert: tag to record; lookup: tag to read (< 0: d.gen)
    bit          has_f;
    fault_code_e fc;
  } exp_t;

  class book_model;
    ment_t ents[logic [63:0]];
    int    rcnt[int];
    exp_t  evq[$];
    int    next_tag;

    // Starts empty.
    function new();
      next_tag = 0;
    endfunction

    // Forgets every order (the DUT was reset).
    function void clear();
      ents.delete();
      rcnt.delete();
      evq.delete();
    endfunction

    // Returns the number of live orders in ref r's row.
    function int row_count(logic [63:0] r);
      int k;
      k = int'(r[HASH_ROWS_W-1:0]);
      return rcnt.exists(k) ? rcnt[k] : 0;
    endfunction

    // Returns an event with nothing in it.
    function exp_t blank();
      exp_t e;
      e.has_d = 1'b0;
      e.d     = '0;
      e.ins   = 1'b0;
      e.gtag  = -1;
      e.has_f = 1'b0;
      e.fc    = FC_NONE;
      return e;
    endfunction

    // Builds the delta the DUT should emit (gen filled in by the caller's rules).
    function delta_t mk_delta(itch_msg_t m, logic [63:0] r, logic side, logic [31:0] price,
                              logic add, logic [31:0] shares, logic [GEN_W-1:0] gen,
                              logic gone);
      delta_t       x;
      logic [IDX_W:0] pi;
      pi         = price_to_idx(price, OPEN);
      x.mtype    = m.mtype;
      x.ts       = m.ts;
      x.ref_num  = r;
      x.side     = side;
      x.price    = price;
      x.in_table = pi[IDX_W];
      x.idx      = pi[IDX_W-1:0];
      x.add      = add;
      x.shares   = shares;
      x.gen      = gen;
      x.gone     = gone;
      return x;
    endfunction

    // Inserts ref r (A, F or U new half); a full row faults but still emits the add.
    function void insert(itch_msg_t m, logic [63:0] r, logic side);
      exp_t e;
      int   k;
      e       = blank();
      k       = int'(r[HASH_ROWS_W-1:0]);
      e.has_d = 1'b1;
      e.ins   = 1'b1;
      e.gtag  = next_tag;
      next_tag++;
      e.d     = mk_delta(m, r, side, m.price, 1'b1, m.shares, '0, 1'b0);
      if (row_count(r) == HASH_WAYS) begin
        e.has_f = 1'b1;
        e.fc    = FC_HASH_FULL;
      end else begin
        ents[r] = '{price: m.price, shares: m.shares, side: side, gtag: e.gtag, gen: '0};
        rcnt[k] = row_count(r) + 1;
      end
      evq.push_back(e);
    endfunction

    // Removes ref r from the book.
    function void remove(logic [63:0] r);
      int k;
      k       = int'(r[HASH_ROWS_W-1:0]);
      ents.delete(r);
      rcnt[k] = rcnt[k] - 1;
    endfunction

    // Queues the minus delta for live ref r.
    function void minus(itch_msg_t m, logic [63:0] r, logic [31:0] shares, logic gone);
      exp_t e;
      e       = blank();
      e.has_d = 1'b1;
      e.gtag  = ents[r].gtag;
      e.d     = mk_delta(m, r, ents[r].side, ents[r].price, 1'b0, shares, ents[r].gen, gone);
      evq.push_back(e);
    endfunction

    // E, C, X: decrement, delete at 0, fault (no delta) on more shares than remain.
    function void decrement(itch_msg_t m);
      exp_t e;
      logic [63:0] r;
      r = m.ref_num;
      if (!ents.exists(r)) return;
      if (m.shares > ents[r].shares) begin
        e       = blank();
        e.has_f = 1'b1;
        e.fc    = FC_NEGATIVE;
        evq.push_back(e);
      end else if (m.shares == ents[r].shares) begin
        minus(m, r, m.shares, 1'b1);
        remove(r);
      end else begin
        minus(m, r, m.shares, 1'b0);
        ents[r].shares = ents[r].shares - m.shares;
      end
    endfunction

    // Applies one accepted message.
    function void apply_msg(itch_msg_t m);
      logic side;
      case (m.mtype)
        "A", "F":      insert(m, m.ref_num, m.side);
        "E", "C", "X": decrement(m);
        "D": begin
          if (ents.exists(m.ref_num)) begin
            minus(m, m.ref_num, ents[m.ref_num].shares, 1'b1);
            remove(m.ref_num);
          end
        end
        "U": begin
          if (ents.exists(m.ref_num)) begin
            side = ents[m.ref_num].side;
            minus(m, m.ref_num, ents[m.ref_num].shares, 1'b1);
            remove(m.ref_num);
            insert(m, m.new_ref, side);
          end
        end
        default: ;
      endcase
    endfunction

    // Applies one accepted setgen (a miss is ignored).
    function void apply_setgen(logic [63:0] r, logic [GEN_W-1:0] g);
      if (ents.exists(r)) begin
        ents[r].gtag = -1;
        ents[r].gen  = g;
      end
    endfunction
  endclass

  // ---------------------------------------------------------------------------------------
  // Testbench state
  // ---------------------------------------------------------------------------------------
  book_model        fm;            // updated when the DUT accepts (gives expected events)
  book_model        sm;            // updated when a stimulus is queued (picks valid shares)
  itch_msg_t        msg_q[$];
  logic [63:0]      sg_ref_q[$];
  logic [GEN_W-1:0] sg_gen_q[$];
  logic [63:0]      recent[$];     // refs most recently queued as inserts
  int               tag_gen[int];
  int               last_fire[logic [63:0]];   // cycle of the last accepted op per ref
  int               last_row_fire[int];        // cycle of the last accepted op per row
  logic             hold_next = 1'b0;
  logic [GEN_W-1:0] gen_next = 16'd1;
  int               hold_len = 0;
  logic             hold_saw_busy = 1'b0;
  int               cycle = 0;
  int               n_checks = 0;
  int               n_fail = 0;
  logic [63:0]      uniq = 64'd1;
  logic [47:0]      ts_ctr = 48'd1000;
  delta_t           last_d;
  int               pool[NPOOL];

  // Coverage counters (each must be non-zero at the end).
  int cov_ins, cov_unew, cov_dec, cov_gone, cov_del, cov_full, cov_neg, cov_sg_gen;
  int cov_b2b_ref, cov_b2b_row, cov_sg_hit, cov_nonbook, cov_hold_empty, cov_gen_change;

  // Records one check.
  function automatic void chk(input bit ok, input string what);
    n_checks++;
    if (!ok) begin
      n_fail++;
      $display("ERROR cycle %0d: %s", cycle, what);
    end
  endfunction

  // ---------------------------------------------------------------------------------------
  // Stimulus helpers
  // ---------------------------------------------------------------------------------------

  // Returns a never-used ref in the given row.
  function automatic logic [63:0] fresh(input int row);
    uniq = uniq + 1;
    return {uniq[49:0], 14'(row)};
  endfunction

  // Returns a whole-cent price `tick` ticks above OPEN.
  function automatic logic [31:0] px(input int tick);
    return OPEN + 32'(tick) * 32'd100;
  endfunction

  // Builds a decoded message.
  function automatic itch_msg_t mk(input logic [7:0] t, input logic [63:0] r,
                                   input logic side, input logic [31:0] price,
                                   input logic [31:0] shares, input logic [63:0] nr);
    itch_msg_t m;
    m         = '0;
    ts_ctr    = ts_ctr + 48'd7;
    m.mtype   = t;
    m.ts      = ts_ctr;
    m.ref_num = r;
    m.new_ref = nr;
    m.side    = side;
    m.price   = price;
    m.shares  = shares;
    m.printable = 1'b1;
    return m;
  endfunction

  // Queues a message (also applied to the queue-time shadow model).
  function automatic void push_msg(input itch_msg_t m);
    sm.apply_msg(m);
    sm.evq.delete();
    msg_q.push_back(m);
    if (m.mtype inside {"A", "F"}) recent.push_front(m.ref_num);
    if (m.mtype == "U") recent.push_front(m.new_ref);
    if (recent.size() > 4) void'(recent.pop_back());
  endfunction

  // Queues an add order.
  function automatic void q_add(input logic [63:0] r, input logic side, input logic [31:0] p,
                                input logic [31:0] sh);
    push_msg(mk("A", r, side, p, sh, '0));
  endfunction

  // Queues an E, C or X.
  function automatic void q_dec(input logic [7:0] t, input logic [63:0] r,
                                input logic [31:0] sh);
    push_msg(mk(t, r, 1'b0, 32'd0, sh, '0));
  endfunction

  // Queues a delete.
  function automatic void q_del(input logic [63:0] r);
    push_msg(mk("D", r, 1'b0, 32'd0, 32'd0, '0));
  endfunction

  // Queues a replace.
  function automatic void q_upd(input logic [63:0] r, input logic [63:0] nr,
                                input logic [31:0] p, input logic [31:0] sh);
    push_msg(mk("U", r, 1'b0, p, sh, nr));
  endfunction

  // Queues a non-book message (a bubble in the hashmap pipeline).
  function automatic void q_nonbook(input logic [7:0] t);
    push_msg(mk(t, fresh(7), 1'b1, px(3), 32'd9, '0));
  endfunction

  // Queues a setgen request.
  function automatic void q_sg(input logic [63:0] r, input logic [GEN_W-1:0] g);
    sg_ref_q.push_back(r);
    sg_gen_q.push_back(g);
  endfunction

  // ---------------------------------------------------------------------------------------
  // Per-cycle driver and checker
  // ---------------------------------------------------------------------------------------

  // Checks that pipe_empty really means nothing is left to come out.
  task automatic check_pipe_empty();
    if (hold) hold_len++;
    else      hold_len = 0;
    if (hold && !pipe_empty) hold_saw_busy = 1'b1;
    if (hold && pipe_empty && hold_saw_busy) begin
      cov_hold_empty++;
      hold_saw_busy = 1'b0;
    end
    if (!hold) hold_saw_busy = 1'b0;
    if (pipe_empty)
      chk(fm.evq.size() == 0 && !d_valid && !fault_req,
          "pipe_empty high while events are still due");
    if (hold_len >= HOLD_DRAIN) chk(pipe_empty, "pipe_empty not high after hold");
  endtask

  // Compares the DUT's delta/fault this cycle with the next expected event.
  task automatic monitor();
    exp_t   e;
    delta_t want;
    if (!(d_valid || fault_req)) return;
    if (fm.evq.size() == 0) begin
      chk(1'b0, $sformatf("unexpected event: d_valid=%0d d=%p fault=%0d", d_valid, d,
                          fault_req));
      return;
    end
    e = fm.evq.pop_front();
    chk(d_valid == e.has_d, $sformatf("d_valid=%0d, expected %0d (exp d=%p)", d_valid,
                                      e.has_d, e.d));
    chk(fault_req == e.has_f, $sformatf("fault_req=%0d, expected %0d", fault_req, e.has_f));
    if (e.has_f) chk(fault_code == e.fc, $sformatf("fault_code %s, expected %s",
                                                   fault_code.name(), e.fc.name()));
    if (fault_req && fault_code == FC_HASH_FULL) cov_full++;
    if (fault_req && fault_code == FC_NEGATIVE)  cov_neg++;
    if (!(e.has_d && d_valid)) return;
    want = e.d;
    if (e.ins) begin
      want.gen         = gen_cur;
      tag_gen[e.gtag]  = int'(d.gen);
    end else if (e.gtag >= 0) begin
      want.gen = GEN_W'(tag_gen[e.gtag]);
    end else begin
      cov_sg_gen++;
    end
    chk(d == want, $sformatf("delta mismatch:\n  got  %p\n  want %p", d, want));
    last_d = d;
    if (e.ins && d.mtype == "U") cov_unew++;
    if (e.ins) cov_ins++;
    if (!e.ins && d.mtype inside {"E", "C", "X"}) cov_dec++;
    if (!e.ins && d.mtype inside {"E", "C", "X"} && d.gone) cov_gone++;
    if (!e.ins && d.mtype inside {"D", "U"}) cov_del++;
  endtask

  // Notes back-to-back coverage for an accepted op on ref r.
  function automatic void note_fire(input logic [63:0] r);
    int row;
    row = int'(r[HASH_ROWS_W-1:0]);
    if (last_fire.exists(r) && cycle - last_fire[r] <= 3) cov_b2b_ref++;
    else if (last_row_fire.exists(row) && cycle - last_row_fire[row] <= 3) cov_b2b_row++;
    last_fire[r]       = cycle;
    last_row_fire[row] = cycle;
  endfunction

  // Applies this cycle's handshakes to the reference model.
  task automatic take_fires();
    itch_msg_t m;
    chk(!(setgen_valid && s_ready), "s_ready high while setgen_valid (setgen has priority)");
    if (hold) chk(!s_ready, "s_ready high during hold");
    if (s_valid && s_ready) begin
      m = msg_q.pop_front();
      if (!(m.mtype inside {"A", "F", "E", "C", "X", "D", "U"})) cov_nonbook++;
      else note_fire(m.ref_num);
      fm.apply_msg(m);
    end
    if (setgen_valid && setgen_ready) begin
      if (fm.ents.exists(sg_ref_q[0])) cov_sg_hit++;
      note_fire(sg_ref_q[0]);
      fm.apply_setgen(sg_ref_q.pop_front(), sg_gen_q.pop_front());
    end
  endtask

  // Advances one cycle: drive at the falling edge, then check and record handshakes.
  task automatic step();
    @(negedge clk);
    s_valid      = msg_q.size() != 0;
    s_msg        = s_valid ? msg_q[0] : '0;
    setgen_valid = sg_ref_q.size() != 0;
    setgen_ref   = setgen_valid ? sg_ref_q[0] : '0;
    setgen_gen   = setgen_valid ? sg_gen_q[0] : '0;
    if (gen_next != gen_cur) cov_gen_change++;
    hold         = hold_next;
    gen_cur      = gen_next;
    #1;
    cycle++;
    if (cycle > TIMEOUT) $fatal(1, "tb_order_hashmap: timeout after %0d cycles", cycle);
    check_pipe_empty();
    monitor();
    take_fires();
  endtask

  // Runs until every queued stimulus is accepted and every expected event has come out.
  task automatic drain();
    int g;
    g = 0;
    do begin
      step();
      g++;
    end while ((msg_q.size() != 0 || sg_ref_q.size() != 0 || fm.evq.size() != 0 ||
                !pipe_empty) && g < 5000);
    repeat (10) step();
    chk(fm.evq.size() == 0 && msg_q.size() == 0, "drain: stimulus or events left over");
  endtask

  // Runs until every queued message has been accepted.
  task automatic wait_msgs();
    while (msg_q.size() != 0) step();
  endtask

  // Resets the DUT (optionally filling some RAM rows with garbage first) and waits out
  // the sweep, checking that nothing is accepted meanwhile.
  task automatic do_reset(input bit preload);
    int busy;
    @(negedge clk);
    rst          = 1'b1;
    s_valid      = 1'b0;
    setgen_valid = 1'b0;
    repeat (3) @(negedge clk);
    // URAM powers up with whatever is in it; make the sweep prove it clears all 4 ways.
    if (preload) begin
      for (int i = 0; i < 64; i++) dut.mem[i] = '1;
      dut.mem[ROWS-1] = '1;
    end
    fm.clear();
    sm.clear();
    recent.delete();
    last_fire.delete();
    last_row_fire.delete();
    rst = 1'b0;
    // Something is waiting on both inputs so the ready signals are exercised.
    busy = 0;
    q_add(fresh(0), 1'b1, px(1), 32'd10);
    q_sg(fresh(0), 16'd3);
    step();
    // A setgen is waiting, so it (not s_msg) is what becomes ready first when the sweep ends.
    while (!setgen_ready && busy < ROWS + 10) begin
      chk(!s_ready && pipe_empty && !d_valid, "activity during the reset sweep");
      busy++;
      step();
    end
    chk(busy >= ROWS - 2 && busy <= ROWS, $sformatf("sweep took %0d cycles", busy));
    drain();
  endtask

  // ---------------------------------------------------------------------------------------
  // Directed tests
  // ---------------------------------------------------------------------------------------

  // After the sweep the garbage rows must be empty: misses, and 4 inserts fit in row 0.
  task automatic test_sweep_cleared();
    logic [63:0] r[4];
    q_dec("E", 64'hFFFF_FFFF_FFFF_FFFF, 32'd1);    // the garbage tag in row 0x3FFF
    q_del(64'hFFFF_FFFF_FFFF_FFFF);
    for (int i = 0; i < 4; i++) begin
      r[i] = fresh(0);
      q_add(r[i], 1'(i), px(5 + i), 32'd100);
    end
    for (int i = 0; i < 4; i++) q_del(r[i]);
    drain();
  endtask

  // A then E/X/C/D on the same ref in consecutive cycles, then at spacings 0..6.
  task automatic test_back_to_back();
    logic [63:0] r;
    r = fresh(100);
    q_add(r, 1'b1, px(10), 32'd100);
    q_dec("E", r, 32'd10);
    q_dec("X", r, 32'd20);
    q_dec("C", r, 32'd5);
    q_del(r);
    q_del(r);                                     // miss
    r = fresh(101);
    q_add(r, 1'b0, px(11), 32'd50);
    q_dec("E", r, 32'd50);                        // full fill -> gone
    q_dec("E", r, 32'd1);                         // miss
    r = fresh(101);
    q_add(r, 1'b0, px(12), 32'd70);
    q_dec("X", r, 32'd70);                        // X to 0 -> gone
    r = fresh(102);
    q_add(r, 1'b1, px(13), 32'd40);
    q_dec("E", r, 32'd41);                        // FC_NEGATIVE, no delta
    q_dec("C", r, 32'd40);                        // full fill
    for (int gap = 0; gap <= 6; gap++) begin
      r = fresh(110 + gap);
      q_add(r, 1'(gap), px(20 + gap), 32'd60);
      repeat (gap) q_nonbook("P");
      q_dec("X", r, 32'd1);
      repeat (gap) q_nonbook("S");
      q_dec("E", r, 32'd2);
      repeat (gap) q_nonbook("Q");
      q_del(r);
    end
    drain();
  endtask

  // The entry's stored {in_table, idx} at every spacing 0..6: an add outside the table (below
  // OPEN, past the last tick, off-cent) or on its edges, then E/X/C/D on the same ref, with
  // another order in the same row in between; U moving an order out of and into the table.
  task automatic test_stored_idx();
    logic [63:0] r, o, u;
    logic [31:0] p[5];
    p[0] = OPEN - 32'd100;      // one tick below the table
    p[1] = px(1024);            // one tick past the last
    p[2] = px(1023);            // last tick (in the table)
    p[3] = OPEN;                // tick 0 (in the table)
    p[4] = px(500) + 32'd37;    // off-cent: stored index is whatever price_to_idx gives
    for (int gap = 0; gap <= 6; gap++) begin
      for (int k = 0; k < 5; k++) begin
        r = fresh(400 + gap);
        o = fresh(400 + gap);
        q_add(r, 1'(k), p[k], 32'd90);
        repeat (gap) q_nonbook("P");
        q_add(o, 1'(~k), px(200 + k), 32'd10);   // same row, other ref
        q_dec("E", r, 32'd10);
        repeat (gap) q_nonbook("S");
        q_dec("X", r, 32'd20);
        q_dec("C", r, 32'd30);
        repeat (gap) q_nonbook("Q");
        q_del(r);
        q_del(o);
      end
      // U into and out of the table, then an immediate lookup on the new ref.
      r = fresh(420 + gap);
      u = fresh(420 + gap);
      q_add(r, 1'b1, px(40), 32'd50);
      q_upd(r, u, OPEN - 32'd500, 32'd40);       // new price below the table
      repeat (gap) q_nonbook("P");
      q_dec("E", u, 32'd5);
      r = fresh(421 + gap);
      q_upd(u, r, px(41), 32'd30);               // back into the table
      q_dec("X", r, 32'd5);
      repeat (gap) q_nonbook("S");
      q_del(r);
    end
    drain();
  endtask

  // Four refs in one row, a fifth faults; freeing a slot lets it in; same-row back-to-back.
  task automatic test_collisions();
    logic [63:0] a[5];
    logic [63:0] b[4];
    for (int i = 0; i < 5; i++) a[i] = fresh(200);
    for (int i = 0; i < 4; i++) q_add(a[i], 1'b1, px(30 + i), 32'd10 + 32'(i));
    q_add(a[4], 1'b0, px(40), 32'd99);            // FC_HASH_FULL, delta still out
    q_dec("E", a[4], 32'd1);                      // miss: it was never stored
    q_del(a[1]);
    q_add(a[4], 1'b0, px(40), 32'd99);            // fits now
    q_dec("E", a[4], 32'd5);
    q_dec("X", a[2], 32'd3);
    for (int i = 0; i < 5; i++) if (i != 1) q_del(a[i]);
    for (int i = 0; i < 4; i++) b[i] = fresh(201);
    for (int i = 0; i < 4; i++) q_add(b[i], 1'b0, px(50 + i), 32'd20);
    for (int i = 0; i < 4; i++) q_dec("E", b[i], 32'(i + 1));
    q_add(fresh(201), 1'b1, px(55), 32'd5);       // 5th in a full row
    for (int i = 0; i < 4; i++) q_del(b[i]);
    q_add(fresh(201), 1'b1, px(56), 32'd6);       // row is empty again
    drain();
  endtask

  // U chains, same-row U, U into a full row, U miss, ops right after a U.
  task automatic test_u_chain();
    logic [63:0] u1, u2, u3, u4, v, w, w2, z;
    logic [63:0] f[4];
    u1 = fresh(300);
    u2 = fresh(301);
    u3 = fresh(302);
    u4 = fresh(302);
    q_add(u1, 1'b1, px(60), 32'd100);
    q_upd(u1, u2, px(61), 32'd80);
    q_upd(u2, u3, px(62), 32'd60);
    q_dec("E", u3, 32'd10);
    q_upd(u3, u4, px(63), 32'd30);                // new ref in the same row
    q_del(u4);
    q_upd(fresh(303), fresh(304), px(64), 32'd5); // miss: nothing at all
    for (int i = 0; i < 4; i++) begin
      f[i] = fresh(305);
      q_add(f[i], 1'b0, px(65), 32'd7);
    end
    v = fresh(306);
    q_add(v, 1'b0, px(66), 32'd8);
    q_upd(v, fresh(305), px(67), 32'd9);          // new half faults FC_HASH_FULL
    w  = fresh(308);
    w2 = fresh(309);
    q_add(w, 1'b1, px(68), 32'd50);
    q_upd(w, w2, px(69), 32'd40);
    q_dec("E", w2, 32'd5);
    q_dec("X", w2, 32'd5);
    q_dec("C", w2, 32'd30);                       // full fill
    z = f[2];
    q_upd(z, fresh(305), px(70), 32'd11);         // frees its own slot first, so it fits
    for (int i = 0; i < 4; i++) if (i != 2) q_del(f[i]);
    drain();
  endtask

  // setgen priority over a message, setgen miss, setgen right after an insert, gen stamping.
  task automatic test_setgen();
    logic [63:0] g1, g2;
    logic [63:0] s[6];
    gen_next = 16'd5;
    g1 = fresh(400);
    q_add(g1, 1'b1, px(80), 32'd100);
    drain();
    gen_next = 16'd6;
    q_sg(g1, 16'd6);
    q_dec("X", g1, 32'd10);                       // presented with the setgen: goes second
    drain();
    chk(last_d.gen == 16'd6 && last_d.ref_num == g1, "X after setgen shows the new gen");
    q_sg(fresh(401), 16'd9);                      // miss: ignored
    drain();
    g2 = fresh(402);
    q_add(g2, 1'b0, px(81), 32'd30);
    wait_msgs();
    q_sg(g2, 16'd9);                              // one cycle after the insert
    q_dec("E", g2, 32'd3);                        // one cycle after the setgen
    q_dec("E", g2, 32'd3);
    drain();
    chk(last_d.gen == 16'd9 && last_d.ref_num == g2, "setgen right after insert forwarded");
    // gen_cur changes every cycle while inserts stream out: each keeps its own stamp.
    for (int i = 0; i < 6; i++) begin
      s[i] = fresh(410 + (i & 1));
      q_add(s[i], 1'b1, px(82), 32'd10);
    end
    for (int i = 0; i < 14; i++) begin
      gen_next = gen_next + 16'd1;
      step();
    end
    for (int i = 0; i < 6; i++) q_dec("X", s[i], 32'd1);
    drain();
    for (int i = 0; i < 6; i++) q_del(s[i]);
    drain();
  endtask

  // hold stops intake (setgen still goes), pipe_empty rises, nothing comes out, then resumes.
  task automatic test_hold();
    logic [63:0] r[6];
    int left;
    for (int i = 0; i < 6; i++) begin
      r[i] = fresh(500 + i);
      q_add(r[i], 1'b0, px(90), 32'd10);
    end
    q_upd(r[0], fresh(510), px(91), 32'd20);
    for (int i = 1; i < 6; i++) q_dec("E", r[i], 32'd1);
    while (msg_q.size() > 4) step();              // stop just after the U went in
    hold_next = 1'b1;
    left = msg_q.size();
    for (int i = 0; i < 20; i++) begin
      if (i == 10) q_sg(r[1], 16'd77);
      step();
    end
    chk(msg_q.size() == left, "messages accepted during hold");
    chk(sg_ref_q.size() == 0, "setgen not accepted during hold");
    chk(pipe_empty, "pipe_empty low at the end of the hold");
    hold_next = 1'b0;
    drain();
    for (int i = 1; i < 6; i++) q_del(r[i]);
    drain();
  endtask

  // Fills some rows, resets mid-run, and checks that everything is gone afterwards.
  task automatic test_reset_again();
    logic [63:0] r[8];
    for (int i = 0; i < 8; i++) begin
      r[i] = fresh(600 + (i & 1));
      q_add(r[i], 1'b1, px(95), 32'd10);
    end
    drain();
    do_reset(1'b0);
    for (int i = 0; i < 8; i++) q_dec("E", r[i], 32'd1);   // all misses now
    for (int i = 0; i < 4; i++) q_add(fresh(600), 1'b0, px(96), 32'd5);
    drain();
  endtask

  // ---------------------------------------------------------------------------------------
  // Random test
  // ---------------------------------------------------------------------------------------

  // Returns a random price: mostly whole-cent ticks inside the table, some outside or odd.
  function automatic logic [31:0] rand_price();
    int c;
    c = $urandom_range(0, 99);
    if (c < 85) return px($urandom_range(0, 1023));
    if (c < 90) return OPEN - 32'($urandom_range(1, 50000));
    if (c < 95) return px(1024) + 32'($urandom_range(0, 50000));
    return px($urandom_range(0, 1023)) + 32'($urandom_range(1, 99));
  endfunction

  // Returns a row for a new random order: crowded pool rows half the time.
  function automatic int rand_row();
    if ($urandom_range(0, 1) == 0) return pool[$urandom_range(0, NPOOL - 1)];
    return int'($urandom_range(0, ROWS - 1));
  endfunction

  // Returns a live ref (per the shadow model), preferring recently added ones.
  function automatic logic [63:0] rand_live();
    int k;
    int n;
    logic [63:0] pick;
    foreach (recent[i])
      if (sm.ents.exists(recent[i]) && $urandom_range(0, 1) == 0) return recent[i];
    k    = $urandom_range(0, sm.ents.size() - 1);
    n    = 0;
    pick = '0;
    foreach (sm.ents[key]) begin
      if (n == k) pick = key;
      n++;
    end
    return pick;
  endfunction

  // Returns E/C/X shares for live ref r: often all of it, rarely too many, else a part.
  function automatic logic [31:0] rand_dec_shares(input logic [63:0] r);
    logic [31:0] rem;
    int c;
    rem = sm.ents[r].shares;
    c   = $urandom_range(0, 99);
    if (c < 25) return rem;
    if (c < 27) return rem + 32'd1;
    return 32'($urandom_range(1, int'(rem)));
  endfunction

  // Queues one random message.
  task automatic rand_msg();
    int          c;
    int          live;
    logic [63:0] r;
    logic [7:0]  t;
    string       nb;
    nb   = "PQBSHRLYI";
    live = sm.ents.size();
    c    = $urandom_range(0, 99);
    if (live > 90) c = 70;                        // keep the book from growing forever
    if (live == 0 || c < 30) begin
      t = ($urandom_range(0, 3) == 0) ? "F" : "A";
      push_msg(mk(t, fresh(rand_row()), 1'($urandom_range(0, 1)), rand_price(),
                  32'($urandom_range(1, 1000)), '0));
    end else if (c < 62) begin
      r = rand_live();
      t = (c < 40) ? "E" : (c < 48) ? "C" : "X";
      q_dec(t, r, rand_dec_shares(r));
    end else if (c < 74) begin
      q_del(rand_live());
    end else if (c < 84) begin
      q_upd(rand_live(), fresh(rand_row()), rand_price(), 32'($urandom_range(1, 1000)));
    end else if (c < 92) begin
      // A miss, often in a row that holds live orders.
      r = ($urandom_range(0, 1) == 0) ? fresh(pool[$urandom_range(0, NPOOL - 1)])
                                      : fresh(rand_row());
      case ($urandom_range(0, 3))
        0:       q_dec("E", r, 32'd1);
        1:       q_dec("X", r, 32'd1);
        2:       q_del(r);
        default: q_upd(r, fresh(rand_row()), px(1), 32'd1);
      endcase
    end else begin
      q_nonbook(nb[$urandom_range(0, nb.len() - 1)]);
    end
  endtask

  // Runs random traffic with gaps, setgens, gen_cur changes and hold episodes.
  task automatic test_random(input int n);
    int hold_left;
    hold_left = 0;
    for (int i = 0; i < NPOOL; i++) pool[i] = int'($urandom_range(0, ROWS - 1));
    for (int i = 0; i < n; i++) begin
      if (msg_q.size() == 0 && $urandom_range(0, 99) < 80) rand_msg();
      if (sg_ref_q.size() == 0 && $urandom_range(0, 99) < 3)
        q_sg((sm.ents.size() != 0 && $urandom_range(0, 9) < 7) ? rand_live() : fresh(1),
             16'($urandom));
      if ($urandom_range(0, 99) < 3) gen_next = gen_next + 16'd1;
      if (!hold_next && $urandom_range(0, 999) < 5) begin
        hold_next = 1'b1;
        hold_left = $urandom_range(3, 30);
      end else if (hold_next) begin
        hold_left--;
        if (hold_left == 0) hold_next = 1'b0;
      end
      step();
    end
    hold_next = 1'b0;
    drain();
  endtask

  // ---------------------------------------------------------------------------------------
  // Main sequence
  // ---------------------------------------------------------------------------------------

  // Checks that every coverage counter was hit.
  task automatic check_coverage();
    $display("coverage: ins=%0d unew=%0d dec=%0d gone=%0d del=%0d full=%0d neg=%0d",
             cov_ins, cov_unew, cov_dec, cov_gone, cov_del, cov_full, cov_neg);
    $display("coverage: sg_gen=%0d sg_hit=%0d b2b_ref=%0d b2b_row=%0d nonbook=%0d",
             cov_sg_gen, cov_sg_hit, cov_b2b_ref, cov_b2b_row, cov_nonbook);
    $display("coverage: hold_empty=%0d gen_change=%0d", cov_hold_empty, cov_gen_change);
    chk(cov_ins > 0 && cov_unew > 0 && cov_dec > 0 && cov_gone > 0 && cov_del > 0,
        "coverage: delta kinds");
    chk(cov_full > 0 && cov_neg > 0, "coverage: faults");
    chk(cov_sg_gen > 0 && cov_sg_hit > 0, "coverage: setgen");
    chk(cov_b2b_ref > 0 && cov_b2b_row > 0, "coverage: back-to-back");
    chk(cov_nonbook > 0 && cov_hold_empty > 0 && cov_gen_change > 0, "coverage: misc");
  endtask

  initial begin
    fm = new();
    sm = new();
    do_reset(1'b1);
    test_sweep_cleared();
    test_back_to_back();
    test_stored_idx();
    test_collisions();
    test_u_chain();
    test_setgen();
    test_hold();
    test_random(RAND_CYCLES);
    test_reset_again();
    check_coverage();
    if (n_fail == 0) begin
      $display("PASS tb_order_hashmap: %0d checks", n_checks);
    end else begin
      $display("FAIL tb_order_hashmap: %0d of %0d checks failed", n_fail, n_checks);
      $fatal(1, "tb_order_hashmap failed");
    end
    $finish;
  end

endmodule
/* verilator lint_on UNUSEDSIGNAL */
