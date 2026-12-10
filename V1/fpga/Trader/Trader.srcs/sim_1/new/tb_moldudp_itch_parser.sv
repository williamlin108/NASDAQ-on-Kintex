`timescale 1ns / 1ps
/*
 * Self-checking Verilator / Vivado unit testbench for moldudp_itch_parser:
 * verifies Ethernet/IPv4(variable IHL)/UDP/MoldUDP64 framing, multi-message
 * cross-beat alignment, dynamic locate latching, halts, sequence gaps, and
 * all required ITCH 5.0 book/trade micro-operations.
 */

module tb_moldudp_itch_parser;
  import hft_pkg::*;

  localparam int unsigned MAX_PKT_BYTES = 1024;
  localparam int unsigned MAX_EXP_EVTS  = 128;

  logic         clk;
  logic         rst_n;
  logic [15:0]  cfg_stock_locate_i;
  logic [63:0]  cfg_target_ticker_i;
  logic [31:0]  cfg_base_price_i;
  logic [15:0]  cfg_itch_udp_port_i;
  logic [63:0]  s_axis_tdata;
  logic [7:0]   s_axis_tkeep;
  logic         s_axis_tvalid;
  logic         s_axis_tlast;
  logic         s_axis_tready;
  itch_event_t  itch_evt_o;
  logic [15:0]  active_locate_o;
  logic         trading_halted_o;
  logic         seq_gap_detected_o;
  logic [31:0]  rx_msg_count_o;

  moldudp_itch_parser dut (
    .clk                 (clk),
    .rst_n               (rst_n),
    .cfg_stock_locate_i  (cfg_stock_locate_i),
    .cfg_target_ticker_i (cfg_target_ticker_i),
    .cfg_base_price_i    (cfg_base_price_i),
    .cfg_itch_udp_port_i (cfg_itch_udp_port_i),
    .s_axis_tdata        (s_axis_tdata),
    .s_axis_tkeep        (s_axis_tkeep),
    .s_axis_tvalid       (s_axis_tvalid),
    .s_axis_tlast        (s_axis_tlast),
    .s_axis_tready       (s_axis_tready),
    .itch_evt_o          (itch_evt_o),
    .active_locate_o     (active_locate_o),
    .trading_halted_o    (trading_halted_o),
    .seq_gap_detected_o  (seq_gap_detected_o),
    .rx_msg_count_o      (rx_msg_count_o)
  );

  initial begin
    clk = 1'b0;
    forever #3.2 clk = ~clk; // 156.25 MHz (6.4 ns period)
  end

  // Packet buffer and scoreboard storage
  logic [7:0]  pkt_buf     [0:MAX_PKT_BYTES-1];
  int          pkt_len;

  itch_event_t exp_q       [0:MAX_EXP_EVTS-1];
  bit          exp_b2b_q   [0:MAX_EXP_EVTS-1]; // Require back-to-back cycle with prior event
  int          exp_wr_idx;
  int          exp_rd_idx;
  int          sboard_err_cnt;
  int          tb_err_cnt;
  int          cycle_cnt;
  int          last_evt_cycle;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      exp_rd_idx     <= 0;
      sboard_err_cnt <= 0;
      cycle_cnt      <= 0;
      last_evt_cycle <= -100;
    end else begin
      cycle_cnt <= cycle_cnt + 1;
      if (itch_evt_o.valid) begin
        if (exp_rd_idx >= exp_wr_idx) begin
          $display("[ERROR] Unexpected itch_evt_o: op=%0d ref=0x%016x",
                   itch_evt_o.op, itch_evt_o.order_ref);
          sboard_err_cnt <= sboard_err_cnt + 1;
        end else begin
          if (itch_evt_o !== exp_q[exp_rd_idx]) begin
            $display("[ERROR] Event #%0d mismatch:", exp_rd_idx);
            $display("  got: op=%0d ref=0x%016x side=%0d px=%0d idx=%0d in_rng=%0b sh=%0d prt=%0b ts=0x%012x",
                     itch_evt_o.op, itch_evt_o.order_ref, itch_evt_o.side, itch_evt_o.price,
                     itch_evt_o.price_idx, itch_evt_o.price_in_range, itch_evt_o.shares,
                     itch_evt_o.printable, itch_evt_o.timestamp_ns);
            $display("  exp: op=%0d ref=0x%016x side=%0d px=%0d idx=%0d in_rng=%0b sh=%0d prt=%0b ts=0x%012x",
                     exp_q[exp_rd_idx].op, exp_q[exp_rd_idx].order_ref, exp_q[exp_rd_idx].side,
                     exp_q[exp_rd_idx].price, exp_q[exp_rd_idx].price_idx,
                     exp_q[exp_rd_idx].price_in_range, exp_q[exp_rd_idx].shares,
                     exp_q[exp_rd_idx].printable, exp_q[exp_rd_idx].timestamp_ns);
            sboard_err_cnt <= sboard_err_cnt + 1;
          end
          if (exp_b2b_q[exp_rd_idx] && (cycle_cnt != (last_evt_cycle + 1))) begin
            $display("[ERROR] Event #%0d ('U' REPLACE_ADD) not back-to-back: delta=%0d cycles",
                     exp_rd_idx, cycle_cnt - last_evt_cycle);
            sboard_err_cnt <= sboard_err_cnt + 1;
          end
          exp_rd_idx <= exp_rd_idx + 1;
        end
        last_evt_cycle <= cycle_cnt;
      end
    end
  end

  /* Append one raw byte to the packet assembly buffer. */
  task automatic pkt_put_u8(input logic [7:0] v);
    pkt_buf[pkt_len] = v;
    pkt_len = pkt_len + 1;
  endtask

  /* Append a 16-bit big-endian integer to the packet assembly buffer. */
  task automatic pkt_put_be16(input logic [15:0] v);
    pkt_put_u8(v[15:8]);
    pkt_put_u8(v[7:0]);
  endtask

  /* Append a 32-bit big-endian integer to the packet assembly buffer. */
  task automatic pkt_put_be32(input logic [31:0] v);
    pkt_put_u8(v[31:24]);
    pkt_put_u8(v[23:16]);
    pkt_put_u8(v[15:8]);
    pkt_put_u8(v[7:0]);
  endtask

  /* Append a 48-bit big-endian timestamp to the packet assembly buffer. */
  task automatic pkt_put_be48(input logic [47:0] v);
    pkt_put_u8(v[47:40]);
    pkt_put_u8(v[39:32]);
    pkt_put_u8(v[31:24]);
    pkt_put_u8(v[23:16]);
    pkt_put_u8(v[15:8]);
    pkt_put_u8(v[7:0]);
  endtask

  /* Append a 64-bit big-endian integer to the packet assembly buffer. */
  task automatic pkt_put_be64(input logic [63:0] v);
    pkt_put_u8(v[63:56]);
    pkt_put_u8(v[55:48]);
    pkt_put_u8(v[47:40]);
    pkt_put_u8(v[39:32]);
    pkt_put_u8(v[31:24]);
    pkt_put_u8(v[23:16]);
    pkt_put_u8(v[15:8]);
    pkt_put_u8(v[7:0]);
  endtask

  /* Initialize Ethernet II + IPv4 (configurable IHL) + UDP + MoldUDP64 headers. */
  task automatic pkt_begin_mold(
    input logic [15:0] ethertype,
    input logic [3:0]  ihl,
    input logic [7:0]  ip_proto,
    input logic [15:0] udp_dst_port,
    input logic [63:0] mold_seq,
    input logic [15:0] mold_msg_cnt
  );
    int opt_bytes;
    pkt_len = 0;
    // Ethernet II (14B)
    pkt_put_be48(48'h0100_5E00_0001);
    pkt_put_be48(48'h0011_2233_4455);
    pkt_put_be16(ethertype);
    // IPv4 header (ihl * 4 bytes; lengths patched by pkt_finalize_lengths)
    pkt_put_u8({4'd4, ihl});
    pkt_put_u8(8'h00);
    pkt_put_be16(16'd0); // Patched later
    pkt_put_be16(16'h1234);
    pkt_put_be16(16'h4000); // DF=1, MF=0, frag_offset=0
    pkt_put_u8(8'd64);
    pkt_put_u8(ip_proto);
    pkt_put_be16(16'h0000);
    pkt_put_be32(32'h0A00_0001);
    pkt_put_be32(32'hEF01_0203);
    opt_bytes = (int'(ihl) * 4) - 20;
    for (int i = 0; i < opt_bytes; i++) begin
      pkt_put_u8(8'h01); // NOP option bytes
    end
    // UDP header (8B)
    pkt_put_be16(16'd54321);
    pkt_put_be16(udp_dst_port);
    pkt_put_be16(16'd0); // Patched later
    pkt_put_be16(16'h0000);
    // MoldUDP64 header (20B: 10B session + 8B seq + 2B msg_count)
    pkt_put_be64("NASDAQ01");
    pkt_put_be16(16'h3031);
    pkt_put_be64(mold_seq);
    pkt_put_be16(mold_msg_cnt);
  endtask

  /* Patch IPv4 total_length and UDP length fields before transmission. */
  task automatic pkt_finalize_lengths(input logic [3:0] ihl, input int trailing_pad_bytes);
    logic [15:0] ip_len16;
    logic [15:0] udp_len16;
    int          udp_off;

    ip_len16  = 16'(pkt_len - 14);
    udp_len16 = ip_len16 - {10'd0, ihl, 2'b00};
    udp_off   = 14 + (int'(ihl) * 4);

    pkt_buf[16]          = ip_len16[15:8];
    pkt_buf[17]          = ip_len16[7:0];
    pkt_buf[udp_off + 4] = udp_len16[15:8];
    pkt_buf[udp_off + 5] = udp_len16[7:0];

    for (int p = 0; p < trailing_pad_bytes; p++) begin
      pkt_put_u8(8'h00);
    end
  endtask

  /* Append ITCH 'R' Stock Directory (39B) message with 2B length prefix. */
  task automatic append_itch_r(input logic [15:0] locate, input logic [63:0] stock);
    pkt_put_be16(16'd39);
    pkt_put_u8("R");
    pkt_put_be16(locate);
    pkt_put_be16(16'd0);
    pkt_put_be48(48'h0000_1000_0001);
    pkt_put_be64(stock);
    for (int i = 19; i < 39; i++) begin
      pkt_put_u8(8'h20);
    end
  endtask

  /* Append ITCH 'S' System Event (12B) message with 2B length prefix. */
  task automatic append_itch_s(input logic [7:0] evt_code);
    pkt_put_be16(16'd12);
    pkt_put_u8("S");
    pkt_put_be16(16'd0);
    pkt_put_be16(16'd0);
    pkt_put_be48(48'h0000_2000_0000);
    pkt_put_u8(evt_code);
  endtask

  /* Append ITCH 'H' Stock Trading Action (25B) message with 2B length prefix. */
  task automatic append_itch_h(input logic [15:0] locate, input logic [7:0] state_ch);
    pkt_put_be16(16'd25);
    pkt_put_u8("H");
    pkt_put_be16(locate);
    pkt_put_be16(16'd0);
    pkt_put_be48(48'h0000_2500_0000);
    pkt_put_be64("AAPL    ");
    pkt_put_u8(state_ch);
    for (int i = 20; i < 25; i++) begin
      pkt_put_u8(8'h20);
    end
  endtask

  /* Append ITCH 'A' (36B) or 'F' (40B) Add Order message with 2B length prefix. */
  task automatic append_itch_add(
    input bit          with_mpid,
    input logic [15:0] locate,
    input logic [47:0] ts,
    input logic [63:0] order_ref,
    input logic [7:0]  side_ch,
    input logic [31:0] shares,
    input logic [31:0] price
  );
    pkt_put_be16(with_mpid ? 16'd40 : 16'd36);
    pkt_put_u8(with_mpid ? "F" : "A");
    pkt_put_be16(locate);
    pkt_put_be16(16'd1);
    pkt_put_be48(ts);
    pkt_put_be64(order_ref);
    pkt_put_u8(side_ch);
    pkt_put_be32(shares);
    pkt_put_be64("AAPL    ");
    pkt_put_be32(price);
    if (with_mpid) begin
      pkt_put_be32("GSCO");
    end
  endtask

  /* Append ITCH 'E' Order Executed (31B) message with 2B length prefix. */
  task automatic append_itch_e(
    input logic [15:0] locate,
    input logic [47:0] ts,
    input logic [63:0] order_ref,
    input logic [31:0] exec_shares
  );
    pkt_put_be16(16'd31);
    pkt_put_u8("E");
    pkt_put_be16(locate);
    pkt_put_be16(16'd2);
    pkt_put_be48(ts);
    pkt_put_be64(order_ref);
    pkt_put_be32(exec_shares);
    pkt_put_be64(64'hDEAD_BEEF_0000_0001);
  endtask

  /* Append ITCH 'C' Order Executed With Price (36B) message with 2B length prefix. */
  task automatic append_itch_c(
    input logic [15:0] locate,
    input logic [47:0] ts,
    input logic [63:0] order_ref,
    input logic [31:0] exec_shares,
    input logic [7:0]  printable_ch,
    input logic [31:0] exec_price
  );
    pkt_put_be16(16'd36);
    pkt_put_u8("C");
    pkt_put_be16(locate);
    pkt_put_be16(16'd3);
    pkt_put_be48(ts);
    pkt_put_be64(order_ref);
    pkt_put_be32(exec_shares);
    pkt_put_be64(64'hDEAD_BEEF_0000_0002);
    pkt_put_u8(printable_ch);
    pkt_put_be32(exec_price);
  endtask

  /* Append ITCH 'X' Order Cancel (23B) message with 2B length prefix. */
  task automatic append_itch_x(
    input logic [15:0] locate,
    input logic [47:0] ts,
    input logic [63:0] order_ref,
    input logic [31:0] canceled_shares
  );
    pkt_put_be16(16'd23);
    pkt_put_u8("X");
    pkt_put_be16(locate);
    pkt_put_be16(16'd4);
    pkt_put_be48(ts);
    pkt_put_be64(order_ref);
    pkt_put_be32(canceled_shares);
  endtask

  /* Append ITCH 'D' Order Delete (19B) message with 2B length prefix. */
  task automatic append_itch_d(
    input logic [15:0] locate,
    input logic [47:0] ts,
    input logic [63:0] order_ref
  );
    pkt_put_be16(16'd19);
    pkt_put_u8("D");
    pkt_put_be16(locate);
    pkt_put_be16(16'd5);
    pkt_put_be48(ts);
    pkt_put_be64(order_ref);
  endtask

  /* Append ITCH 'U' Order Replace (35B) message with 2B length prefix. */
  task automatic append_itch_u(
    input logic [15:0] locate,
    input logic [47:0] ts,
    input logic [63:0] orig_ref,
    input logic [63:0] new_ref,
    input logic [31:0] new_shares,
    input logic [31:0] new_price
  );
    pkt_put_be16(16'd35);
    pkt_put_u8("U");
    pkt_put_be16(locate);
    pkt_put_be16(16'd6);
    pkt_put_be48(ts);
    pkt_put_be64(orig_ref);
    pkt_put_be64(new_ref);
    pkt_put_be32(new_shares);
    pkt_put_be32(new_price);
  endtask

  /* Append ITCH 'P' Non-Cross Trade (44B) message with 2B length prefix. */
  task automatic append_itch_p(
    input logic [15:0] locate,
    input logic [47:0] ts,
    input logic [63:0] order_ref,
    input logic [7:0]  side_ch,
    input logic [31:0] shares,
    input logic [31:0] price
  );
    pkt_put_be16(16'd44);
    pkt_put_u8("P");
    pkt_put_be16(locate);
    pkt_put_be16(16'd7);
    pkt_put_be48(ts);
    pkt_put_be64(order_ref);
    pkt_put_u8(side_ch);
    pkt_put_be32(shares);
    pkt_put_be64("AAPL    ");
    pkt_put_be32(price);
    pkt_put_be64(64'hCAFE_BABE_0000_0099);
  endtask

  /* Append an unhandled variable-length ITCH 'I' NOII (50B) message to test skipping. */
  task automatic append_itch_unknown_noii(input logic [15:0] locate);
    pkt_put_be16(16'd50);
    pkt_put_u8("I");
    pkt_put_be16(locate);
    for (int i = 3; i < 50; i++) begin
      pkt_put_u8(8'hAA);
    end
  endtask

  /* Queue an expected itch_event_t onto the scoreboard. */
  task automatic push_expected(
    input itch_op_e    op,
    input logic [63:0] order_ref,
    input side_e       side,
    input logic [31:0] price,
    input logic [31:0] shares,
    input logic        printable,
    input logic [47:0] ts,
    input bit          must_be_b2b
  );
    itch_event_t ev;
    logic [PRICE_BITS:0] pconv;

    ev               = '0;
    ev.valid         = 1'b1;
    ev.op            = op;
    ev.order_ref     = order_ref;
    ev.side          = side;
    ev.price         = price;
    ev.shares        = shares;
    ev.printable     = printable;
    ev.timestamp_ns  = ts;

    if ((op == ITCH_OP_ADD) || (op == ITCH_OP_REPLACE_ADD) ||
        (op == ITCH_OP_TRADE_P) || ((op == ITCH_OP_EXEC) && (price != 32'd0))) begin
      pconv             = price_to_idx_checked(price, cfg_base_price_i);
      ev.price_idx      = pconv[PRICE_BITS-1:0];
      ev.price_in_range = pconv[PRICE_BITS];
    end

    exp_q[exp_wr_idx]     = ev;
    exp_b2b_q[exp_wr_idx] = must_be_b2b;
    exp_wr_idx            = exp_wr_idx + 1;
  endtask

  /* Drive pkt_buf[0..pkt_len-1] over 64-bit AXI-Stream with optional bubbles/sparse tkeep. */
  task automatic drive_axis_packet(
    input bit inject_bubbles,
    input bit sparse_keep,
    input int ifg_cycles,
    output int stall_cycles
  );
    int idx;
    idx          = 0;
    stall_cycles = 0;
    while (idx < pkt_len) begin
      if (inject_bubbles && (((idx + cycle_cnt) % 5) == 0)) begin
        s_axis_tvalid <= 1'b0;
        s_axis_tlast  <= 1'b0;
        s_axis_tkeep  <= 8'h00;
        s_axis_tdata  <= 64'd0;
        @(posedge clk);
      end

      s_axis_tdata <= 64'd0;
      s_axis_tkeep <= 8'h00;

      if (sparse_keep && ((pkt_len - idx) >= 5) && ((idx % 3) == 1)) begin
        // Exercise sparse non-contiguous tkeep=8'b1011_0101 (5 valid bytes in one beat)
        logic [7:0] mask;
        int         used;
        logic [63:0] dword;
        mask  = 8'b1011_0101;
        used  = 0;
        dword = 64'd0;
        for (int lane = 0; lane < 8; lane++) begin
          if (mask[lane]) begin
            dword[8 * lane +: 8] = pkt_buf[idx + used];
            used = used + 1;
          end
        end
        s_axis_tdata  <= dword;
        s_axis_tkeep  <= mask;
        s_axis_tvalid <= 1'b1;
        s_axis_tlast  <= ((idx + 5) >= pkt_len);
        idx           = idx + 5;
      end else begin
        int          chunk;
        logic [63:0] dword;
        logic [7:0]  kmask;
        chunk = ((pkt_len - idx) > 8) ? 8 : (pkt_len - idx);
        dword = 64'd0;
        kmask = 8'h00;
        for (int lane = 0; lane < chunk; lane++) begin
          dword[8 * lane +: 8] = pkt_buf[idx + lane];
          kmask[lane]          = 1'b1;
        end
        s_axis_tdata  <= dword;
        s_axis_tkeep  <= kmask;
        s_axis_tvalid <= 1'b1;
        s_axis_tlast  <= ((idx + chunk) >= pkt_len);
        idx           = idx + chunk;
      end

      @(posedge clk);
      while (!s_axis_tready) begin
        stall_cycles = stall_cycles + 1;
        @(posedge clk);
      end
    end

    s_axis_tvalid <= 1'b0;
    s_axis_tkeep  <= 8'h00;
    s_axis_tlast  <= 1'b0;
    s_axis_tdata  <= 64'd0;
    repeat (ifg_cycles) @(posedge clk);
  endtask

  /* Wait several clock cycles for pipeline drain and check scalar assertion. */
  task automatic check_cond(input bit cond, input string msg);
    if (!cond) begin
      $display("[ERROR] %s", msg);
      tb_err_cnt = tb_err_cnt + 1;
    end
  endtask

  /* Execute the full verification suite. */
  task automatic run_all_tests();
    int stalls;

    // -------------------------------------------------------------------------
    // Test 1: Reset defaults
    // -------------------------------------------------------------------------
    check_cond(active_locate_o == 16'h0007, "Default active_locate_o mismatch");
    check_cond(trading_halted_o == 1'b0, "Reset trading_halted_o non-zero");
    check_cond(seq_gap_detected_o == 1'b0, "Reset seq_gap_detected_o non-zero");
    check_cond(rx_msg_count_o == 32'd0, "Reset rx_msg_count_o non-zero");

    // -------------------------------------------------------------------------
    // Test 2: Non-IPv4, non-UDP, wrong UDP port, and runt frame filtering
    // -------------------------------------------------------------------------
    pkt_begin_mold(16'h0806, 4'd5, 8'h11, 16'd12345, 64'd1, 16'd1);
    append_itch_d(16'h0007, 48'd100, 64'h1111);
    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b0, 1'b0, 2, stalls);

    pkt_begin_mold(16'h0800, 4'd5, 8'h06, 16'd12345, 64'd1, 16'd1);
    append_itch_d(16'h0007, 48'd100, 64'h1111);
    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b0, 1'b0, 2, stalls);

    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd9999, 64'd1, 16'd1);
    append_itch_d(16'h0007, 48'd100, 64'h1111);
    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b0, 1'b0, 2, stalls);

    // Runt 5-byte frame
    pkt_len = 5;
    for (int i = 0; i < 5; i++) pkt_buf[i] = 8'hFF;
    drive_axis_packet(1'b0, 1'b0, 4, stalls);

    check_cond(rx_msg_count_o == 32'd0, "Filtered/runt frames must not increment rx_msg_count_o");
    check_cond(seq_gap_detected_o == 1'b0, "Filtered frames must not trigger seq_gap_detected_o");

    // -------------------------------------------------------------------------
    // Test 3: Variable IPv4 IHL=7 (28B header), 'R' Stock Directory locate
    //         latching, locate filtering, and immediate same-packet 'A'
    // -------------------------------------------------------------------------
    pkt_begin_mold(16'h0800, 4'd7, 8'h11, 16'd12345, 64'd1, 16'd4);
    append_itch_r(16'h0099, "MSFT    "); // Non-target ticker -> ignore
    append_itch_r(16'h002A, "AAPL    "); // Target ticker -> latch locate 0x002A!
    append_itch_add(1'b0, 16'h0099, 48'h0001_0000_0001, 64'hAAAA_0001, "B", 32'd100, 32'd1_750_500);
    append_itch_add(1'b0, 16'h002A, 48'h0001_0000_0002, 64'hAAAA_0002, "B", 32'd250, 32'd1_752_500);
    push_expected(ITCH_OP_ADD, 64'hAAAA_0002, SIDE_BID, 32'd1_752_500, 32'd250, 1'b0,
                  48'h0001_0000_0002, 1'b0);
    pkt_finalize_lengths(4'd7, 4); // Include 4 trailing Ethernet pad bytes
    drive_axis_packet(1'b0, 1'b0, 6, stalls);
    check_cond(stalls == 0, "Expected zero AXI-Stream stalls on Packet 1");

    check_cond(active_locate_o == 16'h002A, "Failed to latch active_locate_o=0x002A from 'R'");
    check_cond(rx_msg_count_o == 32'd4, "Expected rx_msg_count_o == 4 after Packet 1");
    check_cond(seq_gap_detected_o == 1'b0, "Unexpected seq_gap_detected_o on Packet 1");

    // -------------------------------------------------------------------------
    // Test 4: System Event ('S') & Stock Trading Action ('H') halt logic
    //         plus wildcard UDP port (cfg_itch_udp_port_i == 0)
    // -------------------------------------------------------------------------
    cfg_itch_udp_port_i = 16'd0;
    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd44444, 64'd5, 16'd2);
    append_itch_s("O"); // Start of Messages -> no change
    append_itch_s("M"); // End of Market Hours -> halt=1
    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b0, 1'b0, 5, stalls);
    check_cond(trading_halted_o == 1'b1, "System 'M' did not set trading_halted_o");

    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd44444, 64'd7, 16'd3);
    append_itch_s("E"); // End of System Hours -> stays 1
    append_itch_s("S"); // Start of System Hours -> clears system halt
    append_itch_h(16'h0099, "H"); // Other stock halt -> ignored!
    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b0, 1'b0, 5, stalls);
    check_cond(trading_halted_o == 1'b0, "System 'S' should clear halt when target stock unhalted");

    // Halt target stock ('P'), confirm system 'Q' leaves stock halted until stock 'T'
    cfg_itch_udp_port_i = 16'd12345;
    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd12345, 64'd10, 16'd2);
    append_itch_h(16'h002A, "P");
    append_itch_s("Q");
    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b0, 1'b0, 5, stalls);
    check_cond(trading_halted_o == 1'b1, "Stock 'P' halt must remain active across system 'Q'");

    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd12345, 64'd12, 16'd1);
    append_itch_h(16'h002A, "T");
    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b0, 1'b0, 5, stalls);
    check_cond(trading_halted_o == 1'b0, "Stock 'T' must clear stock halt");

    // -------------------------------------------------------------------------
    // Test 5: Dense multi-message MoldUDP64 packet packing A, F, out-of-range A,
    //         unknown 'I' (50B), E, C('Y'), C('N'), X, D, U, U, P across all
    //         arbitrary 8-byte AXI-Stream boundaries at full 10GbE line rate!
    // -------------------------------------------------------------------------
    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd12345, 64'd13, 16'd12);

    // 1. 'F' Add MPID Order (40B), Ask @ $175.2600 (idx 26)
    append_itch_add(1'b1, 16'h002A, 48'h0002_0000_0001, 64'hBBBB_1001, "S", 32'd300, 32'd1_752_600);
    push_expected(ITCH_OP_ADD, 64'hBBBB_1001, SIDE_ASK, 32'd1_752_600, 32'd300, 1'b0,
                  48'h0002_0000_0001, 1'b0);

    // 2. 'A' Add Order out-of-range below base ($174.9900 -> price_in_range=0)
    append_itch_add(1'b0, 16'h002A, 48'h0002_0000_0002, 64'hBBBB_1002, "B", 32'd150, 32'd1_749_900);
    push_expected(ITCH_OP_ADD, 64'hBBBB_1002, SIDE_BID, 32'd1_749_900, 32'd150, 1'b0,
                  48'h0002_0000_0002, 1'b0);

    // 3. 'A' Add Order sub-penny ($175.0050 -> price_in_range=0)
    append_itch_add(1'b0, 16'h002A, 48'h0002_0000_0003, 64'hBBBB_1003, "S", 32'd50, 32'd1_750_050);
    push_expected(ITCH_OP_ADD, 64'hBBBB_1003, SIDE_ASK, 32'd1_750_050, 32'd50, 1'b0,
                  48'h0002_0000_0003, 1'b0);

    // 4. Unknown 50B 'I' NOII message -> skipped cleanly without losing sync
    append_itch_unknown_noii(16'h002A);

    // 5. 'E' Order Executed (31B) -> printable=1
    append_itch_e(16'h002A, 48'h0002_0000_0005, 64'hAAAA_0002, 32'd100);
    push_expected(ITCH_OP_EXEC, 64'hAAAA_0002, SIDE_BID, 32'd0, 32'd100, 1'b1,
                  48'h0002_0000_0005, 1'b0);

    // 6. 'C' Order Executed With Price (36B, 'Y' -> printable=1)
    append_itch_c(16'h002A, 48'h0002_0000_0006, 64'hBBBB_1001, 32'd120, "Y", 32'd1_752_600);
    push_expected(ITCH_OP_EXEC, 64'hBBBB_1001, SIDE_BID, 32'd1_752_600, 32'd120, 1'b1,
                  48'h0002_0000_0006, 1'b0);

    // 7. 'C' Order Executed With Price (36B, 'N' -> printable=0)
    append_itch_c(16'h002A, 48'h0002_0000_0007, 64'hBBBB_1001, 32'd80, "N", 32'd1_752_600);
    push_expected(ITCH_OP_EXEC, 64'hBBBB_1001, SIDE_BID, 32'd1_752_600, 32'd80, 1'b0,
                  48'h0002_0000_0007, 1'b0);

    // 8. 'X' Order Cancel (23B)
    append_itch_x(16'h002A, 48'h0002_0000_0008, 64'hAAAA_0002, 32'd50);
    push_expected(ITCH_OP_CANCEL, 64'hAAAA_0002, SIDE_BID, 32'd0, 32'd50, 1'b0,
                  48'h0002_0000_0008, 1'b0);

    // 9. 'D' Order Delete (19B)
    append_itch_d(16'h002A, 48'h0002_0000_0009, 64'hBBBB_1002);
    push_expected(ITCH_OP_DELETE, 64'hBBBB_1002, SIDE_BID, 32'd0, 32'd0, 1'b0,
                  48'h0002_0000_0009, 1'b0);

    // 10. 'U' Order Replace #1 (35B) -> 2 back-to-back events!
    append_itch_u(16'h002A, 48'h0002_0000_000A, 64'hAAAA_0002, 64'hCCCC_2001, 32'd400, 32'd1_752_700);
    push_expected(ITCH_OP_REPLACE_DEL, 64'hAAAA_0002, SIDE_BID, 32'd0, 32'd0, 1'b0,
                  48'h0002_0000_000A, 1'b0);
    push_expected(ITCH_OP_REPLACE_ADD, 64'hCCCC_2001, SIDE_BID, 32'd1_752_700, 32'd400, 1'b0,
                  48'h0002_0000_000A, 1'b1);

    // 11. 'U' Order Replace #2 back-to-back (35B) -> 2 back-to-back events!
    append_itch_u(16'h002A, 48'h0002_0000_000B, 64'hCCCC_2001, 64'hCCCC_2002, 32'd500, 32'd1_852_300);
    push_expected(ITCH_OP_REPLACE_DEL, 64'hCCCC_2001, SIDE_BID, 32'd0, 32'd0, 1'b0,
                  48'h0002_0000_000B, 1'b0);
    push_expected(ITCH_OP_REPLACE_ADD, 64'hCCCC_2002, SIDE_BID, 32'd1_852_300, 32'd500, 1'b0,
                  48'h0002_0000_000B, 1'b1);

    // 12. 'P' Non-Cross Trade (44B) -> printable=1
    append_itch_p(16'h002A, 48'h0002_0000_000C, 64'h0000_0000_9999_8888, "S", 32'd225, 32'd1_752_600);
    push_expected(ITCH_OP_TRADE_P, 64'h0000_0000_9999_8888, SIDE_ASK, 32'd1_752_600, 32'd225, 1'b1,
                  48'h0002_0000_000C, 1'b0);

    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b0, 1'b0, 8, stalls);

    check_cond(stalls == 0, "Expected zero mid-frame AXI-Stream stalls on 12-msg burst");
    check_cond(seq_gap_detected_o == 1'b0, "Unexpected seq_gap_detected_o after contiguous Packet 5");
    check_cond(rx_msg_count_o == 32'd24, "Expected rx_msg_count_o == 24 after 12-msg packet");

    // -------------------------------------------------------------------------
    // Test 6: Heartbeat (0x0000), End-of-Session (0xFFFF), and Sequence Gap
    //         plus AXI-Stream bubbles, sparse tkeep, and 0-IFG back-to-back!
    // -------------------------------------------------------------------------
    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd12345, 64'd25, 16'h0000);
    pkt_finalize_lengths(4'd5, 2);
    drive_axis_packet(1'b0, 1'b0, 0, stalls); // 0-IFG into EOS!

    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd12345, 64'd25, 16'hFFFF);
    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b0, 1'b0, 4, stalls);

    check_cond(seq_gap_detected_o == 1'b0, "Heartbeat/EOS must not assert seq_gap_detected_o");
    check_cond(rx_msg_count_o == 32'd24, "Heartbeat/EOS must not increment rx_msg_count_o");

    // Now send seq = 30 (> expected 25) with bubbles & sparse tkeep!
    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd12345, 64'd30, 16'd2);
    append_itch_add(1'b0, 16'h002A, 48'h0003_0000_0001, 64'hDDDD_3001, "B", 32'd700, 32'd1_750_000);
    push_expected(ITCH_OP_ADD, 64'hDDDD_3001, SIDE_BID, 32'd1_750_000, 32'd700, 1'b0,
                  48'h0003_0000_0001, 1'b0);
    append_itch_d(16'h002A, 48'h0003_0000_0002, 64'hDDDD_3001);
    push_expected(ITCH_OP_DELETE, 64'hDDDD_3001, SIDE_BID, 32'd0, 32'd0, 1'b0,
                  48'h0003_0000_0002, 1'b0);
    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b1, 1'b1, 10, stalls);

    check_cond(seq_gap_detected_o == 1'b1, "Expected seq_gap_detected_o == 1 on seq=30 > 25");
    check_cond(rx_msg_count_o == 32'd26, "Expected rx_msg_count_o == 26 after gap packet");

    // -------------------------------------------------------------------------
    // Test 7: 'U' followed immediately by short 12B 'S' + 'A', then truncated
    //         mid-message frame recovery into a 0-IFG valid packet!
    // -------------------------------------------------------------------------
    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd12345, 64'd32, 16'd4);
    append_itch_u(16'h002A, 48'h0004_0000_0001, 64'hCCCC_2002, 64'hCCCC_2003, 32'd600, 32'd1_751_000);
    push_expected(ITCH_OP_REPLACE_DEL, 64'hCCCC_2002, SIDE_BID, 32'd0, 32'd0, 1'b0,
                  48'h0004_0000_0001, 1'b0);
    push_expected(ITCH_OP_REPLACE_ADD, 64'hCCCC_2003, SIDE_BID, 32'd1_751_000, 32'd600, 1'b0,
                  48'h0004_0000_0001, 1'b1);
    append_itch_s("M");
    append_itch_add(1'b0, 16'h002A, 48'h0004_0000_0002, 64'hEEEE_4001, "S", 32'd125, 32'd1_751_100);
    push_expected(ITCH_OP_ADD, 64'hEEEE_4001, SIDE_ASK, 32'd1_751_100, 32'd125, 1'b0,
                  48'h0004_0000_0002, 1'b0);
    append_itch_s("Q");
    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b0, 1'b0, 4, stalls);
    check_cond(trading_halted_o == 1'b0, "Expected halt cleared after 'M' -> 'Q' sequence");

    // Truncated packet (leave ip_len/udp_len=0 and cut 20 bytes off second message)
    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd12345, 64'd36, 16'd2);
    append_itch_d(16'h002A, 48'h0004_0000_0003, 64'hEEEE_4001);
    push_expected(ITCH_OP_DELETE, 64'hEEEE_4001, SIDE_BID, 32'd0, 32'd0, 1'b0,
                  48'h0004_0000_0003, 1'b0);
    append_itch_add(1'b0, 16'h002A, 48'h0004_0000_0004, 64'hFFFF_9999, "B", 32'd999, 32'd1_751_000);
    pkt_len = pkt_len - 20; // Truncate second message mid-stream!
    drive_axis_packet(1'b0, 1'b0, 0, stalls); // 0-IFG directly into valid recovery packet!

    // Valid recovery packet immediately after truncated frame
    pkt_begin_mold(16'h0800, 4'd5, 8'h11, 16'd12345, 64'd38, 16'd1);
    append_itch_add(1'b0, 16'h002A, 48'h0004_0000_0005, 64'hEEEE_5001, "B", 32'd200, 32'd1_755_000);
    push_expected(ITCH_OP_ADD, 64'hEEEE_5001, SIDE_BID, 32'd1_755_000, 32'd200, 1'b0,
                  48'h0004_0000_0005, 1'b0);
    pkt_finalize_lengths(4'd5, 0);
    drive_axis_packet(1'b0, 1'b0, 10, stalls);

    check_cond(rx_msg_count_o == 32'd32, "Expected rx_msg_count_o == 32 after recovery packet");
    check_cond(exp_rd_idx == exp_wr_idx, "Not all expected ITCH events were emitted");
  endtask

  initial begin
    rst_n               = 1'b0;
    cfg_stock_locate_i  = 16'h0007;
    cfg_target_ticker_i = "AAPL    ";
    cfg_base_price_i    = DEFAULT_BASE_PX;
    cfg_itch_udp_port_i = 16'd12345;
    s_axis_tdata        = 64'd0;
    s_axis_tkeep        = 8'h00;
    s_axis_tvalid       = 1'b0;
    s_axis_tlast        = 1'b0;

    pkt_len    = 0;
    exp_wr_idx = 0;
    tb_err_cnt = 0;

    repeat (6) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    run_all_tests();

    if ((sboard_err_cnt + tb_err_cnt) == 0) begin
      $display("[PASS] tb_moldudp_itch_parser: all %0d expected ITCH events & protocol checks passed!",
               exp_wr_idx);
      $finish;
    end else begin
      $display("[FAIL] tb_moldudp_itch_parser: %0d error(s) detected.",
               sboard_err_cnt + tb_err_cnt);
      $fatal(1);
    end
  end

endmodule
