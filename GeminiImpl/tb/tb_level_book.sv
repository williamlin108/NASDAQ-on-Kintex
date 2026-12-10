`timescale 1ns / 1ps
/*
 * tb_level_book: self-checking testbench for level_book.
 *
 * A reference model holds the full level table (both sides, plain ints). The window is
 * checked every idle cycle against the model's slice at the DUT's window_base, the table
 * RAM is compared at checkpoints, and best bid/ask are recomputed from the slice once the
 * stream is quiet. q_shares/q_hit are checked in every delta's own cycle (pre-delta
 * level). The delta source models order_hashmap: messages are accepted only while hold is
 * low, their deltas come out a few cycles later, and pipe_empty is low until the last one
 * has been emitted. Every window shift must happen with that stream drained.
 *
 * Run: see GeminiImpl verification commands (verilator --binary ... --top-module tb_level_book).
 */

module tb_level_book;
  import tracker_pkg::*;

  localparam logic [31:0] OPEN      = 32'd1_000_000;  // $100.00 at index 0
  localparam int          EDGE      = 4;
  localparam int          BASE0     = 496;             // DUT window_base after rst
  localparam int          TIMEOUT   = 3_000_000;       // cycles

  logic               clk;
  logic               rst = 1'b1;
  delta_t             d = '0;
  logic               d_valid = 1'b0;
  logic               pipe_empty = 1'b1;
  logic               hold;
  logic               trade_window = 1'b0;
  logic               bid_valid, ask_valid;
  logic        [31:0] bid_price, ask_price;
  logic [IDX_W-1:0]   bid_idx, ask_idx;
  logic [LEVEL_W-1:0] bid_shares, ask_shares;
  logic               q_side = 1'b0;
  logic [IDX_W-1:0]   q_idx = '0;
  logic [LEVEL_W-1:0] q_shares;
  logic               q_hit;
  logic               fault_req;
  fault_code_e        fault_code;

  level_book #(.OPEN_PRICE(OPEN), .EDGE_TICKS(EDGE)) dut (.*);

  // 100 MHz clock (period only matters relative to the timeout).
  initial clk = 1'b0;
  always #5 clk = ~clk;

  int     ref_tbl [2][TABLE_TICKS];   // reference level table
  delta_t pq [$];                     // deltas accepted but not yet emitted
  int     pdue [$];                   // cycle each one may come out
  int     cyc = 0;
  int     checks = 0, fails = 0;
  int     shifts = 0;
  int     prev_base = BASE0;
  bit     fault_seen [16];
  bit     hold_with_pending;          // hold was seen high while deltas were still queued

  // Counts one check and reports it when it fails.
  task automatic check(input bit ok, input string what);
    checks++;
    if (!ok) begin
      fails++;
      $display("ERROR cycle %0d: %s", cyc, what);
    end
  endtask

  // Builds an in-table (or not) delta for one side and index.
  function automatic delta_t mk(input bit side, input int idx, input bit add,
                                input int shares, input bit in_table = 1'b1);
    delta_t x = '0;
    x.mtype    = add ? "A" : "X";
    x.side     = side;
    x.price    = OPEN + 32'(idx) * 32'd100;
    x.in_table = in_table;
    x.idx      = IDX_W'(idx);
    x.add      = add;
    x.shares   = 32'(shares);
    return x;
  endfunction

  // True when idx is inside the DUT's current window.
  function automatic bit in_win(input int idx);
    int base = int'(dut.window_base);
    return idx >= base && idx < base + WINDOW_TICKS;
  endfunction

  // Compares every window register with the reference table slice.
  task automatic check_window(input string tag);
    int base = int'(dut.window_base);
    bit ok = 1'b1;
    for (int s = 0; s < 2; s++)
      for (int i = 0; i < WINDOW_TICKS; i++)
        if (dut.win[s][i] != LEVEL_W'(ref_tbl[s][base + i])) begin
          if (ok) $display("  window side %0d widx %0d idx %0d: dut %0d ref %0d", s, i,
                           base + i, dut.win[s][i], ref_tbl[s][base + i]);
          ok = 1'b0;
        end
    check(ok, {"window equals table slice: ", tag});
  endtask

  // Compares the whole table RAM with the reference table.
  task automatic check_table(input string tag);
    bit ok = 1'b1;
    for (int s = 0; s < 2; s++)
      for (int i = 0; i < TABLE_TICKS; i++)
        if (dut.tbl[{s[0], i[IDX_W-1:0]}] != LEVEL_W'(ref_tbl[s][i])) begin
          if (ok) $display("  table side %0d idx %0d: dut %0d ref %0d", s, i,
                           dut.tbl[{s[0], i[IDX_W-1:0]}], ref_tbl[s][i]);
          ok = 1'b0;
        end
    check(ok, {"table equals reference: ", tag});
  endtask

  // Per-cycle checks before new inputs are driven: shift handshake, window, faults.
  task automatic monitor();
    if (rst) return;
    if (int'(dut.window_base) != prev_base) begin
      shifts++;
      check(hold && !d_valid && pipe_empty && pq.size() == 0,
            "window shifted only with hold high and the delta stream drained");
      prev_base = int'(dut.window_base);
    end
    if (hold && pq.size() > 0) hold_with_pending = 1'b1;
    if (!hold) check_window("idle cycle");
    if (fault_req) fault_seen[fault_code] = 1'b1;
  endtask

  // Applies an in-table level change to the reference model.
  task automatic apply(input bit side, input logic [IDX_W-1:0] idx, input bit add,
                       input logic [31:0] shares);
    if (add) ref_tbl[side][idx] += int'(shares);
    else     ref_tbl[side][idx] -= int'(shares);
  endtask

  // Advances one cycle: checks, then drives the next due delta (with its q lookup).
  task automatic tick();
    @(negedge clk);
    cyc++;
    monitor();
    if (pq.size() > 0 && pdue[0] <= cyc) begin
      delta_t x = pq.pop_front();
      void'(pdue.pop_front());
      d = x; d_valid = 1'b1; pipe_empty = 1'b0;
      q_side = x.side; q_idx = x.idx;
      #1;
      if (x.in_table) begin
        check(q_hit == in_win(int'(x.idx)), "q_hit matches the window range");
        if (in_win(int'(x.idx)))
          check(q_shares == LEVEL_W'(ref_tbl[x.side][x.idx]), "q_shares shows pre-delta level");
        apply(x.side, x.idx, x.add, x.shares);
      end
    end else begin
      d_valid = 1'b0;
      pipe_empty = (pq.size() == 0);
    end
  endtask

  // Accepts one message (when hold is low); its deltas come out lat cycles later in a row.
  task automatic send(input delta_t ds [$], input int lat = 1);
    while (hold) tick();
    foreach (ds[i]) begin
      pq.push_back(ds[i]);
      pdue.push_back(cyc + lat + i);
    end
    tick();
  endtask

  // One-delta message helper.
  task automatic send1(input bit side, input int idx, input bit add, input int shares,
                       input int lat = 1);
    delta_t ds [$];
    ds.push_back(mk(side, idx, add, shares));
    send(ds, lat);
  endtask

  // Runs until the stream is empty and hold has stayed low for a while (outputs settled).
  task automatic drain();
    int quiet = 0;
    while (quiet < 20) begin
      tick();
      if (pq.size() == 0 && !hold && !d_valid) quiet++;
      else quiet = 0;
    end
  endtask

  // Checks best bid/ask against the reference window slice.
  task automatic check_best(input string tag);
    int base = int'(dut.window_base);
    int bi = -1, ai = -1;
    for (int i = 0; i < WINDOW_TICKS; i++) if (ref_tbl[1][base + i] != 0) bi = base + i;
    for (int i = WINDOW_TICKS - 1; i >= 0; i--) if (ref_tbl[0][base + i] != 0) ai = base + i;
    check(bid_valid == (bi >= 0), {"bid_valid: ", tag});
    if (bi >= 0 && bid_valid) begin
      check(int'(bid_idx) == bi, {"bid_idx: ", tag});
      check(bid_price == OPEN + 32'(bi) * 32'd100, {"bid_price: ", tag});
      check(bid_shares == LEVEL_W'(ref_tbl[1][bi]), {"bid_shares: ", tag});
    end
    check(ask_valid == (ai >= 0), {"ask_valid: ", tag});
    if (ai >= 0 && ask_valid) begin
      check(int'(ask_idx) == ai, {"ask_idx: ", tag});
      check(ask_price == OPEN + 32'(ai) * 32'd100, {"ask_price: ", tag});
      check(ask_shares == LEVEL_W'(ref_tbl[0][ai]), {"ask_shares: ", tag});
    end
  endtask

  // Checks that no fault has been raised since the last reset.
  task automatic check_no_fault(input string tag);
    bit any = 1'b0;
    foreach (fault_seen[i]) any |= fault_seen[i];
    check(!any, {"no fault: ", tag});
  endtask

  // Checks that exactly the expected fault code (and no other) was raised.
  task automatic check_fault(input fault_code_e fc, input string tag);
    bit other = 1'b0;
    foreach (fault_seen[i]) if (i != int'(fc)) other |= fault_seen[i];
    check(fault_seen[fc] && !other, {"fault raised: ", tag});
  endtask

  // Resets the DUT and model; checks hold covers the clear sweep and the table is zero.
  task automatic do_reset();
    int n = 0;
    @(negedge clk);
    rst = 1'b1; d_valid = 1'b0; pipe_empty = 1'b1; trade_window = 1'b0;
    pq.delete(); pdue.delete();
    repeat (3) @(negedge clk);
    rst = 1'b0;
    foreach (ref_tbl[s, i]) ref_tbl[s][i] = 0;
    foreach (fault_seen[i]) fault_seen[i] = 1'b0;
    prev_base = BASE0;
    while (hold) begin
      tick();
      n++;
    end
    check(n >= 2 * TABLE_TICKS && n < 2 * TABLE_TICKS + 8, "hold high for the clear sweep");
    check(int'(dut.window_base) == BASE0, "window_base after reset");
    check_table("cleared after reset");
    drain();
    check(!bid_valid && !ask_valid, "empty book after reset");
  endtask

  // Adds/removes on both sides inside the window and best bid/ask tracking.
  task automatic test_basic();
    do_reset();
    send1(1, 505, 1, 500);
    send1(1, 503, 1, 200);
    send1(0, 510, 1, 300);
    send1(0, 512, 1, 100);
    drain();
    check_best("four adds");
    check(int'(dut.window_base) == BASE0, "no shift away from the edges");
    send1(1, 505, 0, 200);
    drain();
    check_best("partial remove of best bid");
    send1(1, 505, 0, 300);
    drain();
    check_best("best bid removed, next level");
    send1(1, 507, 1, 40);
    send1(0, 510, 0, 300);
    drain();
    check_best("new best bid, best ask removed");
    check_table("basic");
    check_no_fault("basic");
  endtask

  // Back-to-back deltas on the same price, in one message and across messages.
  task automatic test_back_to_back();
    delta_t ds [$];
    ds = '{mk(1, 503, 1, 100), mk(1, 503, 1, 50), mk(1, 503, 0, 30)};
    send(ds);
    // U on the best ask: old half removes, new half adds at the same price next cycle.
    ds = '{mk(0, 512, 0, 100), mk(0, 512, 1, 250)};
    send(ds);
    // A, B, A pattern and two single-delta messages landing on consecutive cycles.
    ds = '{mk(1, 503, 1, 7), mk(1, 507, 1, 9), mk(1, 503, 0, 11)};
    send(ds);
    send1(0, 514, 1, 60);
    send1(0, 514, 0, 20);
    drain();
    check_table("back-to-back same price");
    check_best("back-to-back same price");
    check_no_fault("back-to-back");
  endtask

  // Out-of-table deltas are ignored; in-table deltas outside the window reach only the table.
  task automatic test_out_of_range();
    delta_t ds [$];
    ds = '{mk(1, 503, 1, 999, 1'b0), mk(1, 503, 0, 99999, 1'b0), mk(0, 512, 0, 5000, 1'b0)};
    send(ds);
    drain();
    check_table("out-of-table deltas ignored");
    check_best("out-of-table deltas ignored");
    send1(1, 300, 1, 70);
    send1(0, 900, 1, 80);
    send1(1, 300, 0, 20);
    drain();
    check(int'(dut.window_base) == BASE0, "outside adds do not move a non-empty window");
    check_table("outside-window deltas");
    check_best("outside-window deltas");
    check_no_fault("out of range");
  endtask

  // Shifts up (small and full-window) and the empty-window recentre.
  task automatic test_shift_up();
    do_reset();
    send1(1, 520, 1, 100);
    drain();
    send1(0, 530, 1, 400);
    send1(0, 535, 1, 100);
    send1(0, 560, 1, 77);
    drain();
    check(int'(dut.window_base) == BASE0, "one-sided window away from the low edge stays");
    // Best ask at widx 30: centre (520+526)/2 = 523, new base 507, k = +11.
    send1(0, 526, 1, 50);
    drain();
    check(int'(dut.window_base) == 507, "shift up by 11");
    check_best("after shift up");
    check_table("after shift up");
    send1(1, 690, 1, 11);
    send1(0, 710, 1, 22);
    drain();
    check(int'(dut.window_base) == 507, "outside adds with a non-empty window");
    // Empty the window: recentre on the latest outside add (710), new base 694.
    // Removal order keeps the remaining best levels away from the edges (no early shift).
    send1(0, 535, 0, 100);
    send1(0, 530, 0, 400);
    send1(0, 526, 0, 50);
    send1(1, 520, 0, 100);
    drain();
    check(int'(dut.window_base) == 694, "empty window recentres on the outside add (k >= 32)");
    check_best("after full-window shift up");
    check_no_fault("shift up");
  endtask

  // Shifts down (small and full-window) and the clamps at both table ends.
  task automatic test_shift_down();
    // Bid at widx 2: centre (696+710)/2 = 703, new base 687, k = -7, refills 690.
    send1(1, 696, 1, 5);
    drain();
    check(int'(dut.window_base) == 687, "shift down by 7");
    check_best("after shift down");
    send1(1, 95, 1, 33);
    send1(0, 110, 1, 44);
    send1(1, 100, 1, 55);
    drain();
    send1(1, 690, 0, 11);
    send1(0, 710, 0, 22);
    send1(1, 696, 0, 5);
    drain();
    check(int'(dut.window_base) == 84, "empty window recentres down (k <= -32)");
    check_best("after full-window shift down");
    check_table("after shifts down");
    send1(1, 95, 0, 33);
    send1(0, 110, 0, 44);
    send1(1, 3, 1, 9);
    send1(1, 100, 0, 55);
    drain();
    check(int'(dut.window_base) == 0, "recentre clamps at the table bottom");
    check_best("clamp low");
    send1(0, 1020, 1, 12);
    send1(1, 3, 0, 9);
    drain();
    check(int'(dut.window_base) == TABLE_TICKS - WINDOW_TICKS, "recentre clamps at the table top");
    check_best("clamp high");
    check_table("after clamps");
    check_no_fault("shift down");
  endtask

  // A one-sided window follows its only best price to either edge.
  task automatic test_one_sided();
    do_reset();
    // Bid only, at widx 29 (high edge): recentre on it, base 525 - 16 = 509.
    send1(1, 525, 1, 70);
    drain();
    check(int'(dut.window_base) == 509, "bid-only window follows the bid to the high edge");
    check_best("bid-only shift up");
    // Two-sided (crossed, pre-market) away from the edge rules: no shift.
    send1(0, 511, 1, 30);
    drain();
    check(int'(dut.window_base) == 509, "two-sided book with ask at widx 2 does not shift");
    // Ask only, at widx 2 (low edge): recentre on it, base 511 - 16 = 495.
    send1(1, 525, 0, 70);
    drain();
    check(int'(dut.window_base) == 495, "ask-only window follows the ask to the low edge");
    check_best("ask-only shift down");
    check_table("one-sided");
    check_no_fault("one-sided");
  endtask

  // A shift requested while accepted messages are still in the hashmap pipeline.
  task automatic test_handshake();
    delta_t ds [$];
    do_reset();
    send1(1, 505, 1, 100);
    send1(0, 510, 1, 100);
    drain();
    hold_with_pending = 1'b0;
    // U moves the best ask to widx 29: centre (505+525)/2 = 515, new base 499.
    ds = '{mk(0, 510, 0, 100), mk(0, 525, 1, 100)};
    send(ds, 1);
    // Keep feeding slow messages until hold stops us.
    for (int i = 0; i < 12; i++) begin
      ds = '{mk(1, 505, 1, 1), mk(1, 504, 1, 2)};
      send(ds, 4);
    end
    drain();
    check(hold_with_pending, "hold rose while deltas were still in the pipeline");
    check(int'(dut.window_base) == 499, "shift after the pipeline drained");
    check_best("handshake");
    check_table("handshake");
    check_no_fault("handshake");
  endtask

  // Each fault code, and no false faults (U transient, shift) inside the trading window.
  task automatic test_faults();
    delta_t ds [$];
    do_reset();
    send1(1, 505, 1, 100);
    send1(1, 505, 0, 150);
    drain();
    check_fault(FC_NEGATIVE, "window level below zero");

    do_reset();
    send1(1, 505, 1, 100);
    drain();
    send1(1, 300, 1, 50);
    drain();
    send1(1, 300, 0, 80);
    drain();
    check_fault(FC_NEGATIVE, "table-only level below zero");

    do_reset();
    send1(1, 510, 1, 100);
    send1(0, 505, 1, 100);
    drain();
    check_no_fault("crossed book outside the trading window");
    trade_window = 1'b1;
    drain();
    check_fault(FC_CROSSED, "crossed book in the trading window");

    do_reset();
    send1(1, 505, 1, 100);
    drain();
    check_no_fault("one-sided book outside the trading window");
    trade_window = 1'b1;
    drain();
    check_fault(FC_EMPTY_SIDE, "empty side in the trading window");

    do_reset();
    send1(1, 505, 1, 100);
    send1(0, 510, 1, 100);
    drain();
    trade_window = 1'b1;
    drain();
    // U on the only bid: the side is empty for a cycle inside one message.
    ds = '{mk(1, 505, 0, 100), mk(1, 506, 1, 100)};
    send(ds);
    drain();
    // U to the ask edge: shift to base 499 with the trading window open.
    ds = '{mk(0, 510, 0, 100), mk(0, 525, 1, 100)};
    send(ds);
    drain();
    check(int'(dut.window_base) == 499, "shift inside the trading window");
    check_best("trading window");
    check_no_fault("valid book, U transient and shift in the trading window");
    trade_window = 1'b0;
  endtask

  // Picks an index on one side of the moving centre.
  function automatic int near(input bit side, input int c, input int spread);
    return side ? c - 1 - int'($urandom_range(spread)) : c + 1 + int'($urandom_range(spread));
  endfunction

  // Shares a remove may still take at a level: the model plus deltas not yet emitted.
  function automatic int avail_at(input bit side, input int idx);
    int a = ref_tbl[side][idx];
    foreach (pq[i])
      if (pq[i].in_table && pq[i].side == side && int'(pq[i].idx) == idx)
        a += pq[i].add ? int'(pq[i].shares) : -int'(pq[i].shares);
    return a;
  endfunction

  // Builds a remove of part of an existing level near the centre, or an add if it is empty.
  function automatic delta_t rand_change(input int c);
    bit side = 1'($urandom_range(1));
    int idx = near(side, c, 20);
    int avail = avail_at(side, idx);
    if (avail > 0 && $urandom_range(9) < 4)
      return mk(side, idx, 1'b0, 1 + int'($urandom_range(avail - 1)));
    return mk(side, near(side, c, 12), 1'b1, 1 + int'($urandom_range(499)));
  endfunction

  // Moves the centre one tick along a trend that sometimes reverses (and bounces off the
  // table ends), then removes the level the new centre would cross, as executions would.
  task automatic move_centre(inout int c, inout int dir);
    int a;
    if ($urandom_range(39) == 0) dir = -dir;
    if (c + dir < 40 || c + dir > TABLE_TICKS - 40) dir = -dir;
    c += dir;
    // Up: sells now at c cross; down: buys now at c cross.
    a = avail_at(dir > 0 ? 1'b0 : 1'b1, c);
    if (a > 0) send1(dir > 0 ? 1'b0 : 1'b1, c, 1'b0, a, 1 + int'($urandom_range(3)));
  endtask

  // Random adds/removes/U/out-of-table deltas around a trending centre.
  task automatic test_random();
    int c = 510;
    int dir = 1;
    int start_shifts;
    do_reset();
    start_shifts = shifts;
    for (int m = 0; m < 6000; m++) begin
      delta_t ds [$];
      int kind = int'($urandom_range(99));
      if ($urandom_range(7) == 0) move_centre(c, dir);
      if (kind < 85) begin
        ds.push_back(rand_change(c));
      end else if (kind < 93) begin
        // U-like: remove then add, consecutive cycles.
        delta_t x = rand_change(c);
        ds.push_back(x);
        ds.push_back(mk(x.side, near(x.side, c, 12), 1'b1, 1 + int'($urandom_range(499))));
      end else begin
        ds.push_back(mk(1'($urandom_range(1)), int'($urandom_range(TABLE_TICKS - 1)),
                        1'($urandom_range(1)), int'($urandom_range(100000)), 1'b0));
      end
      send(ds, 1 + int'($urandom_range(3)));
      if ($urandom_range(3) == 0) tick();
      if (m % 250 == 249) begin
        drain();
        check_best("random");
        check_table("random");
      end
    end
    drain();
    check_best("random end");
    check_table("random end");
    check(shifts - start_shifts >= 20, "random walk caused window shifts");
    check_no_fault("random");
    $display("random: %0d shifts", shifts - start_shifts);
  endtask

  // Cycle-timeout guard.
  initial begin
    repeat (TIMEOUT) @(posedge clk);
    $display("FAIL tb_level_book: timeout after %0d cycles", TIMEOUT);
    $fatal(1);
  end

  // Test sequence.
  initial begin
    test_basic();
    test_back_to_back();
    test_out_of_range();
    test_shift_up();
    test_shift_down();
    test_one_sided();
    test_handshake();
    test_faults();
    test_random();
    if (fails == 0) begin
      $display("PASS tb_level_book: %0d checks", checks);
      $finish;
    end else begin
      $display("FAIL tb_level_book: %0d of %0d checks failed", fails, checks);
      $fatal(1);
    end
  end

endmodule
