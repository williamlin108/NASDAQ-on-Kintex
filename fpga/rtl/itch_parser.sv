`timescale 1ns / 1ps
/*
 * itch_parser: decodes one ITCH 5.0 message per AXI-Stream packet into an itch_msg_t.
 *
 * Input: one ITCH message per tlast, byte 0 in s_tdata[7:0] (as re-aligned by
 * udp_mold_parser, or fed directly by the testbench replay). The first CAP_BEATS beats are
 * captured; the message is decoded in the cycle its tlast beat is accepted and held in an
 * output register with valid/ready. s_tready is low while a decoded message waits.
 *
 * Filter (handoff "ITCH message handling", docs/interfaces.md):
 *   - our_locate is latched from the first R whose symbol equals SYMBOL.
 *   - S always passes.
 *   - A F E C X D U P Q B H pass only once locate_valid is set and their locate matches.
 *   - R and every other type (N, L, Y, I, V, W, K, J, h, O, ...) are dropped. Our choice
 *     where the doc is silent: those are ignored, not a fault.
 *
 * Fields follow the ITCH 5.0 spec offsets (big-endian); fields a type does not carry are 0.
 */

module itch_parser
  import tracker_pkg::*;
#(
    parameter logic [63:0] SYMBOL = "AAPL    "   // 8 ASCII chars, space padded
) (
    input  logic        clk,
    input  logic        rst,
    // message stream
    input  logic [63:0] s_tdata,
    input  logic [7:0]  s_tkeep,
    input  logic        s_tlast,
    input  logic        s_tvalid,
    output logic        s_tready,
    // decoded message
    output itch_msg_t   m_msg,
    output logic        m_valid,
    input  logic        m_ready,
    // latched stock locate of SYMBOL
    output logic [15:0] our_locate,
    output logic        locate_valid
);

  // The highest byte any decoded field uses is Q's cross type at offset 39, so 5 beats
  // (40 bytes) are enough; bytes after that are ignored (our choice, smallest capture).
  localparam int CAP_BEATS = 5;
  localparam int CAP_W     = CAP_BEATS * 64;

  // ---------------------------------------------------------------------------
  // Big-endian field helpers on the captured message (byte i at bits [8i+7:8i])
  // ---------------------------------------------------------------------------

  // Returns the message byte at offset off.
  function automatic logic [7:0] byte_at(input logic [CAP_W-1:0] b, input int off);
    return b[8*off +: 8];
  endfunction

  // Returns the big-endian 16-bit field starting at offset off.
  function automatic logic [15:0] be16(input logic [CAP_W-1:0] b, input int off);
    return {byte_at(b, off), byte_at(b, off + 1)};
  endfunction

  // Returns the big-endian 32-bit field starting at offset off.
  function automatic logic [31:0] be32(input logic [CAP_W-1:0] b, input int off);
    return {be16(b, off), be16(b, off + 2)};
  endfunction

  // Returns the big-endian 48-bit field starting at offset off.
  function automatic logic [47:0] be48(input logic [CAP_W-1:0] b, input int off);
    return {be16(b, off), be32(b, off + 2)};
  endfunction

  // Returns the big-endian 64-bit field starting at offset off.
  function automatic logic [63:0] be64(input logic [CAP_W-1:0] b, input int off);
    return {be32(b, off), be32(b, off + 4)};
  endfunction

  // Returns the 8 ASCII symbol bytes at offset off packed so they compare with SYMBOL
  // (first character in the top byte, as a SystemVerilog string literal packs it).
  function automatic logic [63:0] stock_at(input logic [CAP_W-1:0] b, input int off);
    return be64(b, off);
  endfunction

  // Decodes the type-specific fields of a captured message; unused fields stay 0.
  function automatic itch_msg_t decode(input logic [CAP_W-1:0] b);
    itch_msg_t m;
    m       = '0;
    m.mtype = byte_at(b, 0);
    m.ts    = be48(b, 5);
    case (m.mtype)
      "A", "F": begin
        m.ref_num = be64(b, 11);
        m.side    = (byte_at(b, 19) == "B");
        m.shares  = be32(b, 20);
        m.price   = be32(b, 32);
      end
      "E", "X": begin
        m.ref_num = be64(b, 11);
        m.shares  = be32(b, 19);
      end
      "C": begin
        m.ref_num   = be64(b, 11);
        m.shares    = be32(b, 19);
        m.printable = (byte_at(b, 31) == "Y");
        m.price     = be32(b, 32);
      end
      "D": m.ref_num = be64(b, 11);
      "U": begin
        m.ref_num = be64(b, 11);
        m.new_ref = be64(b, 19);
        m.shares  = be32(b, 27);
        m.price   = be32(b, 31);
      end
      "P": begin
        m.ref_num = be64(b, 11);
        m.side    = (byte_at(b, 19) == "B");
        m.shares  = be32(b, 20);
        m.price   = be32(b, 32);
      end
      "Q": begin
        // Shares is 8 bytes on the wire; the struct keeps the low 32 bits.
        m.shares = be32(b, 15);
        m.price  = be32(b, 27);
        m.code   = byte_at(b, 39);
      end
      "S": m.code = byte_at(b, 11);
      "H": m.code = byte_at(b, 19);
      default: ;  // B carries nothing we need; other types are dropped by the filter
    endcase
    return m;
  endfunction

  // Returns 1 for the types that pass when their locate is ours.
  function automatic logic is_stock_type(input logic [7:0] t);
    case (t)
      "A", "F", "E", "C", "X", "D", "U", "P", "Q", "B", "H": return 1'b1;
      default:                                               return 1'b0;
    endcase
  endfunction

  // ---------------------------------------------------------------------------
  // Capture
  // ---------------------------------------------------------------------------
  logic [CAP_W-1:0] cap_q;      // beats already received of the current message
  logic [2:0]       beat_q;     // index of the next beat, saturates at CAP_BEATS
  logic [63:0]      beat_data;  // current beat with bytes outside tkeep zeroed
  logic [CAP_W-1:0] msg_view;   // captured beats plus the current beat
  logic             beat_fire;
  logic             msg_done;   // the tlast beat is accepted this cycle

  // The output register must be free (or emptying) before a tlast beat is accepted;
  // earlier beats wait too, which keeps the rule simple.
  assign s_tready  = !m_valid || m_ready;
  assign beat_fire = s_tvalid && s_tready;
  assign msg_done  = beat_fire && s_tlast;

  // Zeroes the bytes tkeep marks invalid so short final beats leave clean zeros.
  always_comb begin
    for (int i = 0; i < 8; i++) beat_data[8*i +: 8] = s_tkeep[i] ? s_tdata[8*i +: 8] : 8'h00;
  end

  // Overlays the current beat on the capture so the tlast beat can be decoded at once.
  always_comb begin
    msg_view = cap_q;
    for (int k = 0; k < CAP_BEATS; k++) begin
      if (beat_q == 3'(k)) msg_view[64*k +: 64] = beat_data;
    end
  end

  // Stores each accepted beat; the first beat clears the rest so stale bytes never show.
  always_ff @(posedge clk) begin
    if (rst) begin
      cap_q  <= '0;
      beat_q <= '0;
    end else if (beat_fire) begin
      if (beat_q == '0) cap_q <= {{(CAP_W - 64){1'b0}}, beat_data};
      else              cap_q <= msg_view;
      if (s_tlast)                    beat_q <= '0;
      else if (beat_q != CAP_BEATS[2:0]) beat_q <= beat_q + 3'd1;
    end
  end

  // ---------------------------------------------------------------------------
  // Decode and filter
  // ---------------------------------------------------------------------------
  itch_msg_t   dec;
  logic [15:0] dec_locate;
  logic        is_our_r;     // an R for SYMBOL
  logic        keep_msg;     // the decoded message goes downstream

  assign dec        = decode(msg_view);
  assign dec_locate = be16(msg_view, 1);
  assign is_our_r   = (dec.mtype == "R") && (stock_at(msg_view, 11) == SYMBOL);
  assign keep_msg   = (dec.mtype == "S") ||
                      (is_stock_type(dec.mtype) && locate_valid && (dec_locate == our_locate));

  // Latches the locate of the first R for SYMBOL; later Rs for it are ignored (our choice).
  always_ff @(posedge clk) begin
    if (rst) begin
      our_locate   <= '0;
      locate_valid <= 1'b0;
    end else if (msg_done && is_our_r && !locate_valid) begin
      our_locate   <= dec_locate;
      locate_valid <= 1'b1;
    end
  end

  // Holds the decoded message until downstream takes it.
  always_ff @(posedge clk) begin
    if (rst) begin
      m_msg   <= '0;
      m_valid <= 1'b0;
    end else if (msg_done) begin
      // s_tready guarantees the register is free or being emptied this cycle.
      m_msg   <= dec;
      m_valid <= keep_msg;
    end else if (m_ready) begin
      m_valid <= 1'b0;
    end
  end

endmodule
