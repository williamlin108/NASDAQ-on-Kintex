# GeminiImpl: lean rebuild of the one-stock ITCH queue/volume tracker

Written 2026-12-09 (results verified 2026-12-10). A small, complete reimplementation of the original design described in
`master-prompt/` (the latest handoff PDF and the ITCH 5.0 / MoldUDP64 / OUCH 5.0 /
SoupBinTCP specs). It handles only the edge cases the demo needs. Nothing outside this folder
was changed; `V1/` and `master-prompt/` are read-only references.

Scope, per the handoff: one stock, long only, replayed in a testbench, on an XCKU3P -1E
(Alibaba Cloud AS02MC04) with one 156.25 MHz clock (6.4 ns).

## Datapath

```mermaid
flowchart LR
  sfp["SFP 1 / xxv_ethernet_0"] --> mac[eth_rx_mac]
  mac --> mold[udp_mold_parser]
  mold --> itch[itch_parser]
  replay["tb_replay (sim)"] --> itch
  itch --> hm["order_hashmap (UltraRAM)"]
  itch --> vol[volume_tracker]
  hm --> lvl["level_book (BRAM + 32-tick window)"]
  hm --> qp[queue_position]
  lvl --> dec[decision]
  qp --> dec
  vol --> dec
  dec --> ouch["tb_ouch_model (sim)"]
  ouch --> replay
  lvl --> log[spread_logger]
  qp --> log
```

## Files and the handoff module list

| Handoff module | File | What it does |
|---|---|---|
| shared types | [tracker_pkg.sv](rtl/tracker_pkg.sv) | Structs, fault codes, `price_to_idx` (`((p-OPEN_PRICE)*5243)>>19`) |
| MAC | [eth_rx_mac.sv](rtl/eth_rx_mac.sv) | 64-bit XGMII to AXI-Stream; lane-0/4 start; CRC residue check |
| UDP / MoldUDP64 | [udp_mold_parser.sv](rtl/udp_mold_parser.sv) | Strips Eth/IPv4/UDP/Mold headers, emits one ITCH message per packet |
| ITCH parser | [itch_parser.sv](rtl/itch_parser.sv) | Decodes R, S, Q, A/F, E/C, X, D, U, P, H into `itch_msg_t` |
| hashmap | [order_hashmap.sv](rtl/order_hashmap.sv), [delay_align.sv](rtl/delay_align.sv) | 16K rows x 4 ways x 146 bits in UltraRAM, gen counter, forwarding, 16384-cycle reset sweep |
| level table + window | [level_book.sv](rtl/level_book.sv) | 1024 ticks x 24 bits x 2 sides in BRAM, 32-tick register window, recentring |
| queue position | [queue_position.sv](rtl/queue_position.sv) | `before`/`after` for our one resting order; claim by ack-first or add-first |
| volume tracker | [volume_tracker.sv](rtl/volume_tracker.sv) | `acc`/`last`/`deriv` exactly as the handoff's code |
| decision | [decision.sv](rtl/decision.sv) | 6-state FSM, trading window (Q 'O' / H / Q 'H' / `CLOSE_GUARD_TS`), fault cancel |
| logger | [spread_logger.sv](rtl/spread_logger.sv) | One record per change in spread or queue position |
| core wiring | [tracker_core.sv](rtl/tracker_core.sv) | Connects the above; one latched fault (front end > hashmap > level > queue) |
| board top | [main.sv](rtl/main.sv) | xxv_ethernet_0 + core + VIO (reset, trade enable) + ILA (5 packed probes, the free-license limit); LEDs blink on fault |
| tb_replay | [tb_replay.sv](tb/tb_replay.sv) | Streams an ITCH file (2-byte length framing) into the parser and injects messages |
| tb_ouch_model | [tb_ouch_model.sv](tb/tb_ouch_model.sv) | Simulated exchange for our orders (Accepted / Executed / Canceled) |

Port lists and stream rules are in [docs/interfaces.md](docs/interfaces.md).

## Layout

```
GeminiImpl/
  rtl/        synthesizable SystemVerilog (main.sv is the board top)
  tb/         self-checking testbenches, tb_replay, tb_ouch_model
  tb/stubs/   lint/sim-only shells of the Vivado IP (xxv_ethernet_0, vio_0, ila_0, IBUFDS)
  tb/data/    20191230_QQQ.itch (NASDAQ BX ITCH 5.0, QQQ plus all S messages)
  fpga/       XDC (copy of master-prompt's), Vivado project/IP Tcl scripts
  scripts/    run_all_tests.sh
  docs/       interfaces.md
```

## Running the tests

Needs Verilator (5.x). On this Mac the default compiler picks up broken headers in
`/usr/local/include`, so the script uses Homebrew LLVM clang++ by default:

```sh
bash GeminiImpl/scripts/run_all_tests.sh
# other compiler:     CXX=/path/to/clang++ bash GeminiImpl/scripts/run_all_tests.sh
# skip the QQQ day:   SIM_ARGS=+skip_real bash GeminiImpl/scripts/run_all_tests.sh
```

The script lints every module as top with `-Wall`, then the full hierarchy (`main` plus the
stubs), then builds and runs every `tb/tb_*.sv`. Any warning or failed check makes it fail.

Extra real-data runs (from `GeminiImpl/`, using a `tb_tracker_system` build):
`+open_ts=34200000000000 +expect_fault` opens the window at 09:30.

## Building in Vivado

```sh
cd GeminiImpl/fpga
vivado -mode batch -source create_project.tcl
```

`create_project.tcl` generates the Ethernet IP (`create_eth_ip.tcl`) and the VIO/ILA
(`create_debug_ip.tcl`), adds `rtl/*.sv` and the XDC, and sets `main` as top. Then, in the
Tcl console or GUI: `launch_runs impl_1 -to_step write_bitstream -jobs 8`.

Verified 2026-12-10 on Windows, Vivado 2026.1, free BASIC license: synthesis, implementation
and `write_bitstream` complete with no errors and no license error. Timing is met at the real
user clock, 6.206 ns (161.13 MHz: `tx_mii_clk_0` in 10GBASE-R is the 10.3125 Gb/s line rate / 64,
not 156.25 MHz): WNS +0.196 ns, WHS +0.011 ns. Utilization: 39,848 LUTs (24%), 19,813 FFs (6%), 36 URAM
(75%), 8 BRAM tiles (2%), 2 DSPs, 2 GTY channels. The IP_Flow 19-651 "unlicensed" critical
warnings printed while generating `xxv_ethernet_0` are safe to ignore.

The free license allows at most 5 ILA probes (`[Chipscope 16-620]` at synthesis), so `ila_0`
packs its 232 bits into 5 probes; the bit layout is in `create_debug_ip.tcl`.

## Verified results

Run on 2026-12-10 with Verilator 5.054 (macOS, Homebrew LLVM clang++), after the last RTL
edit. `scripts/run_all_tests.sh` reported **ALL PASS (24 items)**:

| Item | Result |
|---|---|
| Lint `-Wall`, each of the 11 modules as top, plus `main` + stubs | 0 warnings each |
| tb_decision | 548 checks |
| tb_eth_rx_mac | 767 checks |
| tb_frontend (XGMII to MAC to mold to core) | 22 checks |
| tb_itch_parser | 202 checks |
| tb_level_book | 22953 checks |
| tb_order_hashmap | 223021 checks |
| tb_queue_position | 155 checks |
| tb_spread_logger | 42 checks |
| tb_tracker_system (directed day + QQQ replay) | 54 checks |
| tb_udp_mold_parser (includes line-rate multi-message frames) | 7968 checks |
| tb_volume_tracker | 114 checks |
| shellcheck of the script | clean |

QQQ replay (window opened at 11:30): 450502 records in 4093568 cycles, 226003 spread-log rows,
3241 orders accepted, 883 fills (88300 shares), 2358 cancels, **no fault**. It ends LONG 100
because the day's last sell never fills.

Same replay with `+open_ts=34200000000000 +expect_fault` (open at 09:30): `FC_EMPTY_SIDE` at
message ts 34328388060191 (09:32:08) after 71 orders and 17 fills, as expected for BX's thin
early book.

## Testbench choices (the handoff left these open)

- **Data: QQQ, not AAPL.** On 2019-12-30 BX's AAPL book is one-sided at 09:30, so the design
  correctly faults with `FC_EMPTY_SIDE` at the open and never trades.
- **Synthetic Q 'O' at 11:30:00.** BX has no Nasdaq opening cross, so the file has no Q
  messages. `tb_tracker_system` injects a Q 'O' for our locate before the first record at or
  after `+open_ts` (default 41400000000000 ns). Between 09:41:56 and 11:19:22, QQQ has 117
  messages where the spread is wider than 31 ticks or one side is empty, which the fixed
  32-tick window cannot hold; after that there are none.
- **OPEN_PRICE = $207.00** (`2_070_000`), in both `main.sv` and the tb. The 1024-tick table
  then covers the day's QQQ adds ($211.20 to $213.69, 0.1st to 99.9th percentile).
- **INTERVAL_SHIFT = 34 (17.2 s) and FILL_K = 2** in `tb_tracker_system`. BX trades QQQ only
  every few seconds, so with a 1 ms interval `last` is almost always 0 and nothing would ever
  trade. `tracker_core`'s defaults (20 and 4) are what `main.sv` uses.
- **OUCH model fill rules:** fill the whole order when the queue ahead is used up, on an
  execution priced through ours, or when an opposite-side add crosses our price. The model
  injects our own ITCH A/E/D into the stream so `queue_position` can claim and track the
  order. Ack-first and add-first claims alternate.

## Deliberate deviations from the handoff

Both were found by the QQQ replay. Each is a one-line change in `decision.sv` with a
why-comment.

1. **Sell side: no queue-too-long cancel.** The spec cancels a claimed sell when
   `before > FILL_K * last`, then LONG re-posts at the best ask with no condition. The
   re-post joins the back of the same queue, so it loops forever (sell, claim, cancel,
   re-sell). Now a sell cancels only when the best ask moves below our price, so the position
   always exits.
2. **Buy entry also requires `!(deriv < -DERIV_DROP)`.** Otherwise IDLE sends a buy that the
   BUY_WORKING cancel rule kills straight away, and buy/cancel repeats for a whole interval.

## Known limitations

- **Not yet run on the board.** The bitstream builds and meets timing (see "Building in
  Vivado"), but it has not been loaded onto an AS02MC04 yet. Tightest margin is WNS +0.196 ns.
- **Dense multi-message MoldUDP frames.** Realigning a message takes ceil(L/8) output beats
  for (L+2)/8 input beats, and there is no input FIFO (handoff). A 128-byte register queue
  absorbs frames of up to about 20 messages at line rate. Back-to-back minimum-gap frames of
  14 or more H messages each still overrun (`FC_OVERRUN`). itch-replay sends one message per
  packet by default, which is fine.
- **The handoff's "2 cycles apart" claim for the hashmap does not hold.** The real
  read-to-delta latency is 6 edges; forwarding covers back-to-back ops 1 to 5 cycles apart.
- **ILA/VIO hub clock** is `tx_mii_clk_0`, so the debug cores need the GT to be up.
- **No OUCH in hardware.** If trading is enabled from the VIO, the first buy never gets an
  ack and the ack timeout raises a fault. The hardware demo is tracking only.
- **09:30 open on BX:** QQQ faults with `FC_EMPTY_SIDE` at 09:32:08 (measured above). AAPL
  faults at the open itself (reported by the system worker, not re-run here).
