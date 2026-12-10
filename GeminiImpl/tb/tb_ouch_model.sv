`timescale 1ns / 1ps
/*
 * tb_ouch_model: a tiny simulated exchange for OUR orders (handoff module list, row
 * tb_ouch_model; OUCH is a testbench model in this demo).
 *
 * Everything here is a testbench choice (the handoff only says the model answers our orders
 * with Accepted, Executed and Canceled):
 *   - Enter: assigns a fresh exchange ref (REF_BASE + n, far above any real ITCH ref),
 *     answers OUCH_ACCEPTED and injects an ITCH A for our order (our locate, side, price,
 *     shares, timestamp of the latest replayed record). With ack_first = 1 the Accepted goes
 *     out first and the A follows; with ack_first = 0 the A is sent and the Accepted follows
 *     DRAIN cycles after it (this exercises both claim races in queue_position).
 *   - Queue-ahead: when our A is injected the model snapshots every order resting at our
 *     side and price in its own book (built from the replayed ITCH); later E/C/X/D/U of
 *     those orders shrink the snapshot.
 *   - Fill model (fills the WHOLE remaining order, then the order is done):
 *       * an E or C at our side and price for an order not ahead of us (so the queue ahead
 *         of us has been used up),
 *       * an E or C at our side priced through ours (buy: lower, sell: higher), or a P
 *         priced through ours,
 *       * an A/F/U on the other side whose price crosses ours (the aggressor would have
 *         traded with us first).
 *     The fill injects an ITCH E for our ref BEFORE the replayed record that triggered it,
 *     then answers OUCH_EXECUTED DRAIN cycles after that E has been sent.
 *   - Cancel with shares left: injects an ITCH D for our ref and answers OUCH_CANCELED
 *     (shares = remaining) DRAIN cycles after the D has been sent. A cancel for an order
 *     already filled is ignored (decision leaves CANCEL_* on the full fill).
 *   - While a request or event is being processed, hold_file stops the replay of new
 *     records so the exchange's answers land in a deterministic place in the stream.
 *
 * Ports to tb_replay: obs_* (next record, shown before it is sent), inj_* (our injected
 * messages, popped by inj_take), inj_done (injected messages fully sent), rec_done (records
 * fully sent), hold_file.
 */

// Testbench-only behavioural code: the model's single clocked process updates its book and
// queues with blocking assignments (it is a sequential program, not hardware), and its
// state variables are given start values at declaration and reset by rst.
/* verilator lint_off BLKSEQ */
/* verilator lint_off PROCASSINIT */
module tb_ouch_model
  import tracker_pkg::*;
#(
    parameter int          MAXB     = 64,
    parameter int          DRAIN    = 40,     // cycles from an injected message to its OUCH event
    parameter logic [63:0] SYMBOL   = "AAPL    ",
    parameter logic [63:0] REF_BASE = 64'hF000_0000_0000_0000
) (
    input  logic              clk,
    input  logic              rst,
    // OUCH
    input  order_req_t        req,
    input  logic              req_valid,
    output ouch_evt_t         evt,
    output logic              evt_valid,
    // replay handshake
    input  logic              obs_valid,
    input  logic [8*MAXB-1:0] obs_msg,
    input  int                obs_len,
    output logic              inj_valid,
    output logic [8*MAXB-1:0] inj_msg,
    output int                inj_len,
    input  logic              inj_take,
    input  int                inj_done,
    input  int                rec_done,
    output logic              hold_file,
    // knobs and statistics
    input  logic              ack_first,
    output int                n_accepted,
    output int                n_executed,
    output int                n_canceled,
    output int                shares_filled
);

  typedef byte unsigned bytes_t[$];

  // One resting order in the model's copy of the replayed book.
  typedef struct packed {
    logic        side;
    logic [31:0] price;
    logic [31:0] shares;
  } ord_t;

  // An OUCH event waiting for its injected message to be sent (wait_seq 0 = no wait).
  typedef struct packed {
    ouch_evt_t e;
    int        wait_seq;
  } pend_t;

  typedef enum logic [1:0] {R_IDLE, R_WAIT, R_DRAIN} rstate_e;
  typedef enum logic [0:0] {E_IDLE, E_DRAIN} estate_e;

  // model book and our order
  ord_t        book[logic [63:0]];
  logic [31:0] ahead[logic [63:0]];
  logic [15:0] locate = '0;
  bit          locate_valid = 1'b0;
  logic [47:0] last_ts = '0;
  logic [63:0] next_ref = REF_BASE;
  bit          o_live = 1'b0;    // our order rests at the exchange
  logic [31:0] o_token = '0;
  logic [63:0] o_ref = '0;
  logic        o_side = 1'b0;
  logic [31:0] o_price = '0;
  logic [31:0] o_rem = '0;
  // replay bookkeeping: an observed add that has not been sent yet is behind a new order
  int          obs_count = 0;
  bit          pend_add = 1'b0;
  logic [63:0] pend_add_ref = '0;
  // queues
  order_req_t  req_q[$];
  pend_t       pend_q[$];
  byte unsigned inj_bytes[$];
  int          inj_lens[$];
  int          inj_pushed = 0;
  // sequencers
  rstate_e     rstate = R_IDLE;
  estate_e     estate = E_IDLE;
  int          r_seq = 0;
  int          r_timer = 0;
  int          e_timer = 0;

  // ---------------------------------------------------------------------------
  // Message helpers
  // ---------------------------------------------------------------------------

  // Returns the big-endian field of n bytes at offset off.
  function automatic logic [63:0] be(input bytes_t b, input int off, input int n);
    logic [63:0] v;
    v = '0;
    for (int i = 0; i < n; i++) v = {v[55:0], b[off+i]};
    return v;
  endfunction

  // Appends v as n big-endian bytes.
  function automatic void put(inout bytes_t b, input logic [63:0] v, input int n);
    for (int i = n - 1; i >= 0; i--) b.push_back(v[8*i +: 8]);
  endfunction

  // Builds the 11-byte ITCH header: type, locate, tracking 0, timestamp.
  function automatic bytes_t hdr(input byte unsigned t);
    bytes_t b;
    b.push_back(t);
    put(b, 64'(locate), 2);
    put(b, 64'd0, 2);
    put(b, 64'(last_ts), 6);
    return b;
  endfunction

  // Queues an injected message for the replay and returns its sequence number.
  function automatic int inject(input bytes_t b);
    foreach (b[i]) inj_bytes.push_back(b[i]);
    inj_lens.push_back(b.size());
    inj_pushed++;
    return inj_pushed;
  endfunction

  // Injects the ITCH A for our order.
  function automatic int inject_add();
    bytes_t b;
    b = hdr("A");
    put(b, o_ref, 8);
    b.push_back(o_side ? "B" : "S");
    put(b, 64'(o_rem), 4);
    put(b, SYMBOL, 8);
    put(b, 64'(o_price), 4);
    return inject(b);
  endfunction

  // Injects an ITCH E executing `shares` of our order.
  function automatic int inject_exec(input logic [31:0] shares);
    bytes_t b;
    b = hdr("E");
    put(b, o_ref, 8);
    put(b, 64'(shares), 4);
    put(b, 64'd0, 8);  // match number
    return inject(b);
  endfunction

  // Injects an ITCH D for our order.
  function automatic int inject_delete();
    bytes_t b;
    b = hdr("D");
    put(b, o_ref, 8);
    return inject(b);
  endfunction

  // Queues an OUCH event.
  function automatic void post_evt(input ouch_kind_e kind, input logic [31:0] shares,
                                   input int wait_seq);
    pend_t p;
    p.e.kind      = kind;
    p.e.token     = o_token;
    p.e.order_ref = o_ref;
    p.e.shares    = shares;
    p.e.price     = o_price;
    p.wait_seq    = wait_seq;
    pend_q.push_back(p);
  endfunction

  // True when a resting order at price p on our side is priced through ours.
  function automatic bit through(input logic [31:0] p);
    return o_side ? (p < o_price) : (p > o_price);
  endfunction

  // True when an order at price p on the other side would trade with ours.
  function automatic bit crosses(input logic [31:0] p);
    return o_side ? (p <= o_price) : (p >= o_price);
  endfunction

  // Fills all our remaining shares in front of the record being observed.
  function automatic void fill_all();
    int seq;
    seq = inject_exec(o_rem);
    post_evt(OUCH_EXECUTED, o_rem, seq);
    o_live = 1'b0;
    o_rem  = '0;
  endfunction

  // Reduces the queue-ahead snapshot entry for ref r by n shares (all when n = 0).
  function automatic void shrink_ahead(input logic [63:0] r, input logic [31:0] n);
    if (!ahead.exists(r)) return;
    if (n == 0 || ahead[r] <= n) ahead.delete(r);
    else ahead[r] = ahead[r] - n;
  endfunction

  // Applies the fill model to one replayed record (before the book update).
  function automatic void check_fill(input bytes_t b);
    logic [63:0] r;
    logic [31:0] n;
    r = be(b, 11, 8);
    case (b[0])
      "E", "C": begin
        n = 32'(be(b, 19, 4));
        if (book.exists(r)) begin
          if (book[r].side == o_side && book[r].price == o_price) begin
            if (ahead.exists(r)) shrink_ahead(r, n);
            else fill_all();
          end else if (book[r].side == o_side && through(book[r].price)) begin
            fill_all();
          end
        end
      end
      "P": if ((b[19] == "B") == o_side && through(32'(be(b, 32, 4)))) fill_all();
      "A", "F": if ((b[19] == "B") != o_side && crosses(32'(be(b, 32, 4)))) fill_all();
      "U": begin
        shrink_ahead(r, 32'd0);
        if (book.exists(r) && book[r].side != o_side && crosses(32'(be(b, 31, 4)))) fill_all();
      end
      "X": shrink_ahead(r, 32'(be(b, 19, 4)));
      "D": shrink_ahead(r, 32'd0);
      default: ;
    endcase
  endfunction

  // Applies one replayed record to the model's book.
  function automatic void update_book(input bytes_t b);
    logic [63:0] r;
    logic [31:0] n;
    ord_t        o;
    r = be(b, 11, 8);
    case (b[0])
      "A", "F": begin
        o.side   = (b[19] == "B");
        o.shares = 32'(be(b, 20, 4));
        o.price  = 32'(be(b, 32, 4));
        book[r]  = o;
        pend_add = 1'b1;
        pend_add_ref = r;
      end
      "E", "C", "X": if (book.exists(r)) begin
        n = 32'(be(b, 19, 4));
        o = book[r];
        if (o.shares <= n) book.delete(r);
        else begin
          o.shares = o.shares - n;
          book[r]  = o;
        end
      end
      "D": book.delete(r);
      "U": if (book.exists(r)) begin
        o = book[r];
        book.delete(r);
        o.shares = 32'(be(b, 27, 4));
        o.price  = 32'(be(b, 31, 4));
        book[be(b, 19, 8)] = o;
        pend_add = 1'b1;
        pend_add_ref = be(b, 19, 8);
      end
      default: ;
    endcase
  endfunction

  // Handles one record shown by the replay before it is sent.
  function automatic void observe(input bytes_t b);
    obs_count++;
    pend_add = 1'b0;
    if (b.size() < 11) return;
    last_ts = 48'(be(b, 5, 6));
    if (b[0] == "R" && b.size() >= 19 && !locate_valid && be(b, 11, 8) == SYMBOL) begin
      locate       = 16'(be(b, 1, 2));
      locate_valid = 1'b1;
    end
    if (!locate_valid || 16'(be(b, 1, 2)) != locate || b[0] == "S") return;
    if (o_live) check_fill(b);
    update_book(b);
  endfunction

  // The two request handlers take the whole request for readability; is_cancel was already
  // decoded by the caller and a cancel only needs the token, so some bits stay unused.
  /* verilator lint_off UNUSEDSIGNAL */
  // Starts a new order: fresh ref, queue-ahead snapshot, injected A and the Accepted.
  function automatic int do_enter(input order_req_t q);
    int seq;
    o_token = q.token;
    o_ref   = next_ref;
    next_ref++;
    o_side  = q.side;
    o_price = q.price;
    o_rem   = q.shares;
    ahead.delete();
    foreach (book[r]) begin
      // An observed add that has not reached the tracker yet will land behind our A.
      if (book[r].side == o_side && book[r].price == o_price &&
          !(pend_add && rec_done < obs_count && r == pend_add_ref))
        ahead[r] = book[r].shares;
    end
    if (ack_first) post_evt(OUCH_ACCEPTED, '0, 0);
    seq = inject_add();
    if (!ack_first) post_evt(OUCH_ACCEPTED, '0, seq);
    o_live = 1'b1;
    return seq;
  endfunction

  // Cancels our order if it still has shares at the exchange.
  function automatic int do_cancel(input order_req_t q);
    int seq;
    if (!o_live || q.token != o_token || o_rem == 0) return 0;
    seq = inject_delete();
    post_evt(OUCH_CANCELED, o_rem, seq);
    o_live = 1'b0;
    o_rem  = '0;
    return seq;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Packs a message for the inj port (byte i at bits [8i+7:8i]).
  function automatic logic [8*MAXB-1:0] head_msg();
    logic [8*MAXB-1:0] v;
    v = '0;
    if (inj_lens.size() != 0)
      for (int i = 0; i < inj_lens[0] && i < MAXB; i++) v[8*i +: 8] = inj_bytes[i];
    return v;
  endfunction

  // Unpacks the observed record.
  function automatic bytes_t obs_bytes();
    bytes_t b;
    for (int i = 0; i < obs_len; i++) b.push_back(obs_msg[8*i +: 8]);
    return b;
  endfunction

  // ---------------------------------------------------------------------------
  // The model: one process, sampled on the rising edge, outputs updated with <=
  // ---------------------------------------------------------------------------

  // Runs the exchange: pops injections, observes records, sequences requests and events.
  always @(posedge clk) begin
    if (rst) begin
      // forget everything, so a testbench can run several replays after one another
      book.delete();
      ahead.delete();
      req_q.delete();
      pend_q.delete();
      inj_bytes.delete();
      inj_lens.delete();
      locate_valid = 1'b0;
      o_live       = 1'b0;
      o_rem        = '0;
      pend_add     = 1'b0;
      obs_count    = 0;
      inj_pushed   = 0;
      rstate       = R_IDLE;
      estate       = E_IDLE;
      inj_valid <= 1'b0;
      inj_len   <= 0;
      inj_msg   <= '0;
      hold_file <= 1'b0;
      evt_valid <= 1'b0;
      evt       <= '0;
      n_accepted    <= 0;
      n_executed    <= 0;
      n_canceled    <= 0;
      shares_filled <= 0;
    end else begin
      // the replay took the head injection in the previous cycle
      if (inj_take && inj_lens.size() != 0) begin
        for (int i = 0; i < inj_lens[0]; i++) void'(inj_bytes.pop_front());
        void'(inj_lens.pop_front());
      end
      if (obs_valid) observe(obs_bytes());
      if (req_valid) req_q.push_back(req);

      // request sequencer: one request at a time, finished when its events went out
      case (rstate)
        R_IDLE: if (req_q.size() != 0) begin
          order_req_t q;
          q = req_q.pop_front();
          r_seq  = q.is_cancel ? do_cancel(q) : do_enter(q);
          rstate = R_WAIT;
        end
        R_WAIT: if (pend_q.size() == 0 && inj_done >= r_seq) begin
          r_timer = DRAIN;
          rstate  = R_DRAIN;
        end
        default: begin  // R_DRAIN: let the tracker finish (claim, setgen) before records flow
          r_timer--;
          if (r_timer <= 0) rstate = R_IDLE;
        end
      endcase

      // event sequencer: each event waits for its injected message plus DRAIN cycles
      evt_valid <= 1'b0;
      case (estate)
        E_IDLE: if (pend_q.size() != 0 && inj_done >= pend_q[0].wait_seq) begin
          if (pend_q[0].wait_seq == 0) begin
            evt       <= pend_q[0].e;
            evt_valid <= 1'b1;
            void'(pend_q.pop_front());
            n_accepted <= n_accepted + 1;
          end else begin
            e_timer = DRAIN;
            estate  = E_DRAIN;
          end
        end
        default: begin
          e_timer--;
          if (e_timer <= 0) begin
            evt       <= pend_q[0].e;
            evt_valid <= 1'b1;
            case (pend_q[0].e.kind)
              OUCH_ACCEPTED: n_accepted <= n_accepted + 1;
              OUCH_EXECUTED: begin
                n_executed    <= n_executed + 1;
                shares_filled <= shares_filled + int'(pend_q[0].e.shares);
              end
              default: n_canceled <= n_canceled + 1;
            endcase
            void'(pend_q.pop_front());
            estate = E_IDLE;
          end
        end
      endcase

      inj_valid <= (inj_lens.size() != 0);
      inj_len   <= (inj_lens.size() != 0) ? inj_lens[0] : 0;
      inj_msg   <= head_msg();
      hold_file <= (rstate != R_IDLE) || (req_q.size() != 0) || (pend_q.size() != 0);
    end
  end

endmodule
/* verilator lint_on PROCASSINIT */
/* verilator lint_on BLKSEQ */
