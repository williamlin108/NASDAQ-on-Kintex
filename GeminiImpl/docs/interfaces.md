# GeminiImpl module interfaces

Contract between the GeminiImpl modules, written 2026-12-09 before the modules were built.
Types live in [`rtl/tracker_pkg.sv`](../rtl/tracker_pkg.sv). The design spec is the handoff
in `master-prompt/ITCH spread tracker FPGA handoff.pdf`; this file only pins down the
details the handoff leaves open (port names, widths, cycle timing).

## Global rules

- One clock `clk` (the Ethernet IP's `tx_mii_clk_0`, 156.25 MHz) and one synchronous,
  active-high reset `rst`. No other clocks.
- No initial blocks except to initialise memory contents.
- No `/` or `%` on variables. Register the result of every wide compare (mini array ref
  match, 32-level priority encoders) before it is used.
- Memories: only `order_hashmap` (UltraRAM, `(* ram_style = "ultra" *)`) and `level_book`
  (block RAM, `(* ram_style = "block" *)`). Synchronous read, at most two ports.
  Register arrays only for the mini array, the level window and single counters.
- Every module that can detect a fault has `output logic fault_req` (high for at least
  one cycle) and `output fault_code_e fault_code`. `tracker_core` latches the first one
  into the global `fault` and `fault_code`, held until `rst`. Modules that react to a
  fault take `input logic fault`.

## Streams

| Stream | Signals | Rule |
|---|---|---|
| Byte stream (frames, messages) | `tdata[63:0]`, `tkeep[7:0]`, `tlast`, `tvalid`, `tready` | AXI-Stream. Byte 0 in `tdata[7:0]`. `tkeep` is all ones except possibly on the `tlast` beat, where it is contiguous from bit 0. |
| Decoded message | `itch_msg_t msg`, `valid`, `ready` | One message per handshake. Downstream snoopers use `fire = valid && ready`. |
| Delta | `delta_t d`, `d_valid` | **No ready.** At most one delta per cycle, in message order. Consumers must accept every delta. |
| OUCH request | `order_req_t req`, `req_valid` | One-cycle pulse. The testbench model always accepts. |
| OUCH event | `ouch_evt_t evt`, `evt_valid` | One-cycle pulse. Seen by `decision` and `queue_position`. |
| Log | `log_rec_t rec`, `rec_valid` | One-cycle pulse, no ready. |

## Datapath

```
XGMII -> eth_rx_mac -> udp_mold_parser -> itch_parser -> order_hashmap -> deltas -> level_book
                                                 |              (contains        -> queue_position
                                                 |               delay_align)
                                                 +-> volume_tracker  (snoops msg fire)
                                                 +-> decision        (snoops msg fire: Q, H, S, ts)
```

`eth_rx_mac` and `udp_mold_parser` form the front end used in hardware. `tracker_core`
starts at `itch_parser`, so the testbench replay can feed messages straight in.

## Stalls (`hold`)

The delta stream has no back-pressure. Instead, a module that needs a quiet stream
raises `hold`:

- `order_hashmap.hold = level_book.hold | queue_position.hold` (OR'ed in `tracker_core`).
- While `hold` is high, `order_hashmap` accepts no new message (`s_ready = 0`), but it
  still accepts `setgen` requests and still finishes and emits the messages already in its
  pipeline.
- `order_hashmap.pipe_empty` is high when no message is inside its pipeline, so no
  more deltas will appear until a new message is accepted. A module that raised `hold`
  waits for `pipe_empty` (and its own internal pipeline to drain) before it relies on
  a quiet stream.
- `hold` must come from a register (not combinationally from `s_valid` etc.).

## Module ports

All modules also have `input logic clk, rst`. Parameters shown with their defaults.

### eth_rx_mac
```
input  logic [63:0] xgmii_rxd, input logic [7:0] xgmii_rxc,   // from the PCS, every cycle
output logic [63:0] m_tdata, output logic [7:0] m_tkeep, output logic m_tlast, m_tvalid,
input  logic m_tready,                                         // only for overrun detection
output logic fault_req, output fault_code_e fault_code         // FC_BAD_CRC, FC_OVERRUN
```
Start of frame in XGMII lane 0 or lane 4. Output frame starts at the destination MAC,
preamble/SFD/FCS stripped. CRC-32 checked; a mismatch raises `FC_BAD_CRC` at frame end
(the frame bytes have already gone downstream; there is no frame buffer). A beat with
`m_tvalid && !m_tready` raises `FC_OVERRUN`.

### udp_mold_parser
```
parameter logic [15:0] UDP_PORT = 16'd12345
input  s_tdata, s_tkeep, s_tlast, s_tvalid, output s_tready     // frame stream
output m_tdata, m_tkeep, m_tlast, m_tvalid, input m_tready      // one ITCH message per tlast
output logic fault_req, output fault_code_e fault_code          // FC_SEQ_GAP
```
Fixed offsets: Ethernet 14 B, IPv4 20 B, UDP 8 B, MoldUDP64 20 B (session 10, sequence 8,
count 2), then `[BE16 length][message]` repeated `count` times. A frame that is not
EtherType 0x0800 / IHL 5 / protocol 17 / destination port `UDP_PORT` is dropped. Each
message is re-aligned so its byte 0 is in `tdata[7:0]` of its first beat. The first
packet after reset sets the expected sequence number; afterwards `seq != expected`
raises `FC_SEQ_GAP`; `expected = seq + count`.

### itch_parser
```
parameter logic [63:0] SYMBOL = "AAPL    "                      // 8 ASCII chars, space padded
input  s_tdata, s_tkeep, s_tlast, s_tvalid, output s_tready     // message stream
output itch_msg_t m_msg, output logic m_valid, input logic m_ready
output logic [15:0] our_locate, output logic locate_valid
```
Latches `our_locate` from the R message whose symbol equals `SYMBOL`. Passes S always,
and A F E C X D U P Q B H whose stock locate equals `our_locate`. Drops everything
else (including R and unknown types).

### order_hashmap (instantiates delay_align)
```
parameter logic [31:0] OPEN_PRICE
input  itch_msg_t s_msg, input logic s_valid, output logic s_ready   // every message
input  logic hold
input  logic [GEN_W-1:0] gen_cur
input  logic setgen_valid, input logic [63:0] setgen_ref, input logic [GEN_W-1:0] setgen_gen,
output logic setgen_ready
output delta_t d, output logic d_valid
output logic pipe_empty
output logic fault_req, output fault_code_e fault_code               // FC_HASH_FULL, FC_NEGATIVE
```
Accepts every message type; non-book types are consumed with no delta. After `rst` it
clears all rows (`s_ready = 0` until done). Per message:

| Msg | Deltas emitted (in order) |
|---|---|
| A, F | `add=1`, shares/price/side from the message, `gen = gen_cur` (insert) |
| E, C | `add=0`, shares from the message, price/side/gen from the entry; `gone=1` when remaining hits 0 (entry deleted) |
| X | `add=0`, shares from the message, entry keeps its gen |
| D | `add=0`, shares = entry remaining, `gone=1` |
| U | first `add=0` for the old ref (as D, `gone=1`), then next cycle `add=1` for `new_ref` with the old side, new price, new shares, `gen = gen_cur` |
| lookup miss | nothing |

`gen_cur` is sampled in the cycle the insert delta is emitted, and that same value is
written into the entry. `in_table`/`idx` come from `price_to_idx(price, OPEN_PRICE)`.
`setgen` is a read-modify-write that sets the matching entry's gen (miss = ignored, no
delta) and has priority over `s_msg`. Back-to-back operations on the same row must see
each other's writes (forwarding).

### level_book
```
parameter logic [31:0] OPEN_PRICE, parameter int EDGE_TICKS = 4
input  delta_t d, input logic d_valid
input  logic pipe_empty
output logic hold
input  logic trade_window                       // sanity checks only inside the window
output logic bid_valid, output logic [31:0] bid_price, output logic [IDX_W-1:0] bid_idx,
output logic [LEVEL_W-1:0] bid_shares
output logic ask_valid, output logic [31:0] ask_price, output logic [IDX_W-1:0] ask_idx,
output logic [LEVEL_W-1:0] ask_shares
input  logic q_side, input logic [IDX_W-1:0] q_idx,
output logic [LEVEL_W-1:0] q_shares, output logic q_hit      // q_hit = q_idx inside the window
output logic fault_req, output fault_code_e fault_code       // FC_NEGATIVE, FC_CROSSED, FC_EMPTY_SIDE
```
Timing contract: the window registers absorb a delta at the clock edge that ends the
cycle in which `d_valid` is high. `q_shares`/`q_hit` are combinational from the window
registers, so in the cycle a delta is valid they show the level **before** that delta.
`bid_*`/`ask_*` are registered and may lag a few cycles.

### queue_position
```
parameter int ACK_TIMEOUT = 100000, parameter int CLAIM_TIMEOUT = 100000
input  delta_t d, input logic d_valid
output logic q_side, output logic [IDX_W-1:0] q_idx      // our side and price index
input  logic [LEVEL_W-1:0] q_shares, input logic q_hit
input  logic send_valid, input logic send_side, input logic [IDX_W-1:0] send_idx,
input  logic [31:0] send_shares
input  ouch_evt_t evt, input logic evt_valid              // uses OUCH_ACCEPTED (claim)
output logic [GEN_W-1:0] gen_cur                          // starts at 1
output logic setgen_valid, output logic [63:0] setgen_ref, output logic [GEN_W-1:0] setgen_gen,
input  logic setgen_ready
input  logic pipe_empty, output logic hold
output logic in_flight                                    // sent, not yet claimed
output logic claimed                                      // our order is in the book and tracked
output logic [31:0] shares_before, shares_after, our_remaining
input  logic fault
output logic fault_req, output fault_code_e fault_code    // FC_MINI_OVERFLOW, FC_ACK_TIMEOUT,
                                                          // FC_CLAIM_TIMEOUT, FC_QUEUE_IDENTITY,
                                                          // FC_EXEC_BEHIND, FC_NEGATIVE
```
`our_remaining` follows our order's ITCH deltas (so it stays consistent with the level);
fills for the position are counted by `decision` from OUCH Executed. The tracked order
ends (`claimed = 0`) when the delta for our ref has `gone = 1`.

### volume_tracker
```
parameter int INTERVAL_SHIFT = 20, parameter bit COUNT_Q = 1'b0
input  itch_msg_t msg, input logic msg_fire
output logic [31:0] acc, output logic [31:0] last, output logic signed [32:0] deriv
```
Exactly the handoff's code: E +shares, C +shares if printable, P +shares, Q only if
`COUNT_Q`, B ignored; every message advances the interval index.

### decision
```
parameter logic [31:0] ORDER_SHARES = 100, parameter logic [31:0] FILL_K = 4,
parameter logic [32:0] DERIV_DROP = 1000, parameter logic [47:0] CLOSE_GUARD_TS = 48'd57000000000000
input  itch_msg_t msg, input logic msg_fire               // Q, H, S and ts for the trading window
input  logic trade_enable                                 // VIO in hardware
input  logic fault
input  logic bid_valid, input logic [31:0] bid_price, input logic [IDX_W-1:0] bid_idx,
input  logic [LEVEL_W-1:0] bid_shares
input  logic ask_valid, input logic [31:0] ask_price, input logic [IDX_W-1:0] ask_idx
input  logic claimed, input logic [31:0] shares_before
input  logic [31:0] last, input logic signed [32:0] deriv
input  ouch_evt_t evt, input logic evt_valid
output order_req_t req, output logic req_valid
output logic send_valid, output logic send_side, output logic [IDX_W-1:0] send_idx,
output logic [31:0] send_shares                           // pulses with req_valid for a new order
output logic trade_window                                 // window open and not halted
output logic [2:0] state, output logic [31:0] position
```
Trading window: opens on the first Q with cross type 'O'; closes when a message's
`ts >= CLOSE_GUARD_TS` or on S end-of-market ('M') / end-of-system ('E'); an H with a
state other than 'T' pauses it until a Q with cross type 'H'.

### spread_logger
```
input  logic fault
input  logic [47:0] ts
input  logic bid_valid, input logic [31:0] bid_price, input logic ask_valid, input logic [31:0] ask_price
input  logic [31:0] shares_before, input logic [31:0] shares_after
output log_rec_t rec, output logic rec_valid
```
Emits a record whenever the spread, before or after changes; silent after a fault.

### tracker_core
```
parameter logic [63:0] SYMBOL, OPEN_PRICE, and the decision / volume / queue parameters
input  s_tdata, s_tkeep, s_tlast, s_tvalid, output s_tready   // message stream into itch_parser
input  logic ext_fault_req, input fault_code_e ext_fault_code // front end: CRC, overrun, gap
input  logic trade_enable
output order_req_t req, output logic req_valid
input  ouch_evt_t evt, input logic evt_valid
output log_rec_t log_rec, output logic log_valid
output logic fault, output fault_code_e fault_code
plus debug outputs for the ILA: best bid/ask, before/after, state, position, last, deriv
```
