`timescale 1ns / 1ps
/*
 * msg_fifo: the input FIFO between udp_mold_parser and tracker_core. It absorbs the cycles
 * the tracker is not ready (level-window re-centres, hashmap holds) so that several ITCH
 * messages packed in one MoldUDP64 packet do not back up udp_mold_parser's byte queue into
 * eth_rx_mac (FC_OVERRUN). Without it only one message per packet was safe.
 *
 * First-word fall-through with a bypass: when the FIFO is empty a beat goes straight from
 * s_* to m_* in the same cycle, so an idle FIFO adds no latency. Beats that cannot go out
 * are kept in a two-entry output queue, then in block RAM (DEPTH beats). Reads from the RAM
 * take one cycle and are only issued when the output queue will have room, so a backlog
 * drains at one beat per cycle.
 *
 * s_tready is !full from a register: it does not depend on m_tready, which cuts the
 * tracker's ready path off from udp_mold_parser's queue.
 *
 * tkeep is stored as a 3-bit count: udp_mold_parser's beats always keep bytes 0..n-1, so a
 * beat is {tlast, n-1, tdata}, 68 bits (one 512 x 72 RAMB36 at DEPTH 512).
 */
module msg_fifo #(
  parameter int DEPTH = 512      // beats of block RAM (power of two), 4 KB at 512
) (
  input  logic        clk,
  input  logic        rst,
  input  logic [63:0] s_tdata,
  input  logic [7:0]  s_tkeep,
  input  logic        s_tlast,
  input  logic        s_tvalid,
  output logic        s_tready,
  output logic [63:0] m_tdata,
  output logic [7:0]  m_tkeep,
  output logic        m_tlast,
  output logic        m_tvalid,
  input  logic        m_tready
);

  localparam int AW = $clog2(DEPTH);
  localparam int W  = 68;

  logic [W-1:0]  mem [DEPTH];
  logic [AW-1:0] wp, rp;
  logic [AW:0]   ram_n;          // beats in the RAM not yet read out
  logic          rd_pend;        // rd_q holds a beat read last cycle
  logic [W-1:0]  rd_q;
  logic [W-1:0]  oq0, oq1;       // output queue, oq0 is the oldest
  logic [1:0]    oq_n;

  logic [W-1:0] s_word;
  logic         empty_all, bypass, s_fire, pop, store, to_oq, to_ram, rd_en, push;
  logic [W-1:0] push_word;
  logic [1:0]   oq_left;         // entries left in the output queue after this cycle's pop

  /* Encode a beat's tkeep (bytes 0..n-1, n >= 1) as n - 1. */
  function automatic logic [2:0] keep_code(input logic [7:0] k);
    keep_code = 3'd0;
    for (int i = 1; i < 8; i++) if (k[i]) keep_code = 3'(i);
  endfunction

  assign s_word    = {s_tlast, keep_code(s_tkeep), s_tdata};
  assign empty_all = (ram_n == '0) && !rd_pend && (oq_n == 2'd0);
  assign s_tready  = !ram_n[AW];
  assign s_fire    = s_tvalid && s_tready;

  // Output: the oldest queued beat, or the input itself when nothing is queued.
  assign m_tvalid = (oq_n != 2'd0) || (empty_all && s_tvalid);
  assign m_tdata  = (oq_n != 2'd0) ? oq0[63:0] : s_tdata;
  assign m_tkeep  = (oq_n != 2'd0) ? (8'hFF >> (3'd7 - oq0[66:64])) : s_tkeep;
  assign m_tlast  = (oq_n != 2'd0) ? oq0[67] : s_tlast;

  assign bypass  = empty_all && s_tvalid && m_tready;
  assign pop     = m_tready && (oq_n != 2'd0);
  assign oq_left = oq_n - 2'(pop);
  assign store   = s_fire && !bypass;
  // Straight into the output queue only when nothing older is in the RAM or in flight.
  assign to_oq   = store && (ram_n == '0) && !rd_pend && (oq_left != 2'd2);
  assign to_ram  = store && !to_oq;
  // A read lands next cycle; issue it only if the queue will have room for it then.
  assign rd_en   = (ram_n != '0) && (32'(oq_left) + 32'(rd_pend) < 2);
  assign push      = rd_pend || to_oq;
  assign push_word = rd_pend ? rd_q : s_word;

  /* Block RAM: one write and one registered read per cycle. */
  always_ff @(posedge clk) begin
    if (to_ram) mem[wp] <= s_word;
    if (rd_en)  rd_q <= mem[rp];
  end

  /* Pointers, the RAM count, and the output queue (pop, then push one beat). */
  always_ff @(posedge clk) begin
    if (rst) begin
      wp      <= '0;
      rp      <= '0;
      ram_n   <= '0;
      rd_pend <= 1'b0;
      oq_n    <= 2'd0;
    end else begin
      if (to_ram) wp <= wp + 1'b1;
      if (rd_en)  rp <= rp + 1'b1;
      ram_n   <= ram_n + (AW+1)'(to_ram) - (AW+1)'(rd_en);
      rd_pend <= rd_en;
      oq_n    <= oq_left + 2'(push);
      if (pop) begin
        oq0 <= (oq_n == 2'd2) ? oq1 : push_word;
        if (oq_n == 2'd2 && push) oq1 <= push_word;
      end else if (push) begin
        if (oq_n == 2'd0) oq0 <= push_word;
        else              oq1 <= push_word;
      end
    end
  end

endmodule
