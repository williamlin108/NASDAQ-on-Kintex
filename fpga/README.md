# FPGA: one-stock ITCH queue and volume tracker

SystemVerilog for the Alibaba Cloud AS02MC04 board (AMD Kintex UltraScale+ XCKU3P, speed
grade -1E). It receives NASDAQ TotalView-ITCH 5.0 over MoldUDP64 on 10G Ethernet (SFP 1),
rebuilds the book for one stock, tracks the queue position of our one resting order and the
traded volume, and decides when to buy and sell (long only). Its orders go out as OUCH 5.0
over UDP on SFP 2, where the host's simulated exchange answers them; SFP 2 also carries
telemetry to the host and control frames from it. The wire formats are in
[docs/protocol.md](../docs/protocol.md).

The design spec is the handoff in [`master-prompt/`](../master-prompt/) (the handoff PDF plus
the ITCH 5.0, MoldUDP64, OUCH 5.0 and SoupBinTCP specs). Everything runs on one 156.25 MHz
clock (6.4 ns), except SFP 2's transmit side, which crosses to its own clock in an XPM FIFO.

| | |
|---|---|
| **Status** | Simulation: all tests pass. Virtual FPGA: a full QQQ day trades end to end with the DPDK host. Vivado: bitstream builds and meets timing. Board: not yet run. |
| **Tools** | Vivado 2026.1 (free license), Verilator 5.x for lint and simulation |
| **Part** | `xcku3p-ffvb676-1-e` |

## Contents

- [Datapath](#datapath)
- [Modules](#modules)
- [Folder layout](#folder-layout)
- [Building in Vivado](#building-in-vivado)
- [Programming the board and debugging](#programming-the-board-and-debugging)
- [Running the tests](#running-the-tests)
- [Virtual FPGA](#virtual-fpga)
- [Verified results](#verified-results)
- [Testbench choices](#testbench-choices)
- [Deliberate deviations from the handoff](#deliberate-deviations-from-the-handoff)
- [Known limitations](#known-limitations)

## Datapath

![FPGA block diagram: SFP 1 front end, volume and spread trackers, decision, and the SFP 2 OUCH link](../docs/img/fpga-block-diagram.svg)

In simulation `tb_replay` and `tb_ouch_model` stand in for the network; on the board the
host's `itch-replay` streams ITCH into SFP 1 and answers the OUCH orders on SFP 2.

## Modules

| Handoff module | File | What it does |
|---|---|---|
| Shared types | [tracker_pkg.sv](rtl/tracker_pkg.sv) | Structs, fault codes, `price_to_idx` (`((p-OPEN_PRICE)*5243)>>19`) |
| MAC | [eth_rx_mac.sv](rtl/eth_rx_mac.sv) | 64-bit XGMII to AXI-Stream; lane-0/4 start; CRC residue check |
| UDP / MoldUDP64 | [udp_mold_parser.sv](rtl/udp_mold_parser.sv) | Strips Eth/IPv4/UDP/Mold headers, drops other stocks' messages (pre-filter), emits one ITCH message at a time |
| Input FIFO (not in the handoff) | [msg_fifo.sv](rtl/msg_fifo.sv) | 4 KB block-RAM FIFO between the parser and the tracker; absorbs tracker stalls, bypassed (0 cycles) when empty |
| ITCH parser | [itch_parser.sv](rtl/itch_parser.sv) | Decodes R, S, Q, A/F, E/C, X, D, U, P, H into `itch_msg_t` |
| Hashmap | [order_hashmap.sv](rtl/order_hashmap.sv), [delay_align.sv](rtl/delay_align.sv) | 16K rows x 4 ways x 157 bits in UltraRAM (handoff's 146 + stored table index), gen counter, forwarding, 16384-cycle reset sweep |
| Level table + window | [level_book.sv](rtl/level_book.sv) | 1024 ticks x 24 bits x 2 sides in BRAM, 32-tick register window, recentring |
| Queue position | [queue_position.sv](rtl/queue_position.sv) | `before`/`after` for our one resting order; claim by ack-first or add-first |
| Volume tracker | [volume_tracker.sv](rtl/volume_tracker.sv) | `acc`/`last`/`deriv` exactly as the handoff's code |
| Decision | [decision.sv](rtl/decision.sv) | 6-state FSM, trading window (Q 'O' / H / Q 'H' / `CLOSE_GUARD_TS`), fault cancel |
| Logger | [spread_logger.sv](rtl/spread_logger.sv) | One record per change in spread or queue position |
| Core wiring | [tracker_core.sv](rtl/tracker_core.sv) | Connects the above; one latched fault (front end > hashmap > level > queue) |
| SFP 2 receive | [sfp2_rx.sv](rtl/sfp2_rx.sv) | OUCH `A`/`E`/`C` to `ouch_evt_t`; control frames (learn host MAC/IP, RESET, TRADE); counts dropped/bad frames |
| SFP 2 transmit | [sfp2_tx.sv](rtl/sfp2_tx.sv) | OUCH `O`/`X` from `order_req_t` and 48-byte telemetry, as Eth/IPv4/UDP frames with FCS, to XGMII words. Prebuilt: IPv4 checksums and the first word's CRC are kept ready and the CRC runs while the words go out, so an order's first word is written the cycle after it is requested |
| SFP 2 clock crossing | [sfp2_tx_cdc.sv](rtl/sfp2_tx_cdc.sv) | XPM async FIFO from `clk` to `tx_mii_clk_1`; cut-through (a frame starts once 4 of its words are in); an empty FIFO mid-frame ends the frame as an error and counts an underrun |
| Board top | [main.sv](rtl/main.sv) | `xxv_ethernet_0` + core + SFP 2 link + VIO (reset, trade enable) + ILA; LEDs blink on fault |
| tb_replay | [tb_replay.sv](tb/tb_replay.sv) | Streams an ITCH file (2-byte length framing) into the parser and injects messages |
| tb_ouch_model | [tb_ouch_model.sv](tb/tb_ouch_model.sv) | Simulated exchange for our orders (Accepted / Executed / Canceled) |

Port lists and stream rules are in [docs/interfaces.md](docs/interfaces.md).

## Folder layout

```
fpga/
├── rtl/                 synthesizable SystemVerilog (main.sv is the board top)
├── tb/                  self-checking testbenches, tb_replay, tb_ouch_model
│   ├── stubs/           lint/sim-only shells of the Vivado IP (xxv_ethernet_0, vio_0, ila_0, IBUFDS, xpm_fifo_async)
│   └── data/            20191230_QQQ.itch (NASDAQ BX ITCH 5.0, QQQ plus all S messages)
├── vivado/
│   ├── create_project.tcl   builds the whole Vivado project from source
│   ├── create_eth_ip.tcl    10GBASE-R Ethernet IP (xxv_ethernet_0)
│   ├── create_debug_ip.tcl  VIO and ILA debug cores
│   ├── alibaba_cloud_fpga.xdc  board pins and clocks (copy of master-prompt's)
│   ├── ip_cache/        committed Vivado IP cache: skips IP synthesis on rebuilds
│   ├── bitstream/       committed main.bit + main.ltx from the last verified build
│   └── build/           generated Vivado project (git-ignored, rebuilt every run)
├── sim/vfpga/           virtual FPGA: main.sv in Verilator, SFP ports bridged to Linux TAPs
├── scripts/             run_all_tests.sh
└── docs/                interfaces.md
```

## Building in Vivado

From the repo root:

```sh
vivado -mode batch -source fpga/vivado/create_project.tcl
```

This deletes and recreates `fpga/vivado/build/tracker.xpr`. It generates the Ethernet IP and
the VIO/ILA, adds `rtl/*.sv` and the XDC, and sets `main` as top. Then build the bitstream,
either from the GUI (open `tracker.xpr`, **Generate Bitstream**) or in the Tcl console:

```tcl
launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
```

The bitstream lands in `fpga/vivado/build/tracker.runs/impl_1/main.bit`. A full build takes
about 25 minutes, mostly implementation.

**IP cache.** `create_project.tcl` points the project at `fpga/vivado/ip_cache/`. When an IP's
settings match a cached entry, Vivado reuses its synthesized checkpoint instead of running
that IP's out-of-context synthesis again. If you change an IP's settings in the Tcl scripts,
Vivado adds a new cache entry on the next build; commit it.

**Do not edit settings inside `build/`.** It is regenerated every run. Make lasting changes in
the Tcl scripts, the XDC or the RTL.

### Free-license notes

- The Ethernet IP is used in its 10GBASE-R PCS/PMA-only mode, which needs no license key.
  Generating it still prints `IP_Flow 19-651` "unlicensed" critical warnings; they are safe
  to ignore. The bitstream builds without a license error.
- The free (BASIC) license allows at most **5 ILA probes** (more fails synthesis with
  `[Chipscope 16-620]`). Total width is not limited, so `ila_0` packs its 232 bits into 5
  probes; the bit layout is in [create_debug_ip.tcl](vivado/create_debug_ip.tcl).

### Expected warnings

A clean build reports about 130 synthesis warnings (about 220 when the IP is synthesized
again instead of coming from the IP cache), 5 implementation warnings, 21 methodology
items and 16 `check_timing` items. None need action:

| Item | Source | Why it is fine |
|---|---|---|
| `TIMING-7` (4, critical) | Inside `xxv_ethernet_0` | The IP's own crossings between each channel's recovered RX clock and `txoutclk_out[0]` (`rx_core_clk`), handled by its RX FIFOs; positive slack. Confirm on hardware. |
| `LUTAR-1` (12) | `dbg_hub`, `xxv_ethernet_0` | Xilinx IP reset synchronizers |
| `SYNTH-6` (2), `Synth 8-6057` | `level_book`, `order_hashmap` | RAM output registers not used; timing is met without them |
| `XDCB-5` (2) | ILA constraints | Slow pattern search in Xilinx's XDC; runtime only |
| `XDCC-7` (1) | `alibaba_cloud_fpga.xdc` line 38 | Same 6.4 ns reference clock also declared by the IP |
| `Synth 8-7129` (~100) | `decision` | Unused fields of the ITCH message struct are trimmed |
| `check_timing` (16) | LEDs, SFP sideband, reset | Slow board pins, false-pathed on purpose |

## Programming the board and debugging

1. Connect the JTAG cable and open **Hardware Manager** → **Open Target** → **Auto Connect**.
2. **Program Device** with `fpga/vivado/bitstream/main.bit` and the probes file
   `fpga/vivado/bitstream/main.ltx` (or the ones from your own build).
3. Use the VIO to control the design and the ILA to watch it.

The committed bitstream matches the source at the commit that added it. After any RTL change,
rebuild and replace both files.

The host can do the same as the VIO over SFP 2 (RESET, TRADE on/off), and the dashboard
shows the FPGA's telemetry, so the VIO and ILA are only needed when SFP 2 is not working.
Bring-up steps for the whole system: [docs/BRINGUP.md](../docs/BRINGUP.md).

**VIO (`vio_0`)**

| Port | Width | Use |
|---|---|---|
| `probe_out0` | 1 | `rst`: one synchronous reset for all user logic (starts 0) |
| `probe_out1` | 1 | `trade_enable`: 1 lets the decision module trade (starts 0 = off). Trading is on if this **or** the host's TRADE control frame turns it on |
| `probe_in0` | 1 | `fault`: global latched fault flag |
| `probe_in1` | 4 | `fault_code` (`fault_code_e` in `tracker_pkg.sv`, first fault wins) |

**ILA (`ila_0`, 1024 samples).** Bits are listed MSB first. To trigger on one field, set the
other bits of that probe to X.

| Probe | Width | Contents |
|---|---|---|
| `probe0` | 66 | best bid valid, best bid price[31:0], best ask valid, best ask price[31:0] |
| `probe1` | 64 | shares_before[31:0], shares_after[31:0] |
| `probe2` | 35 | decision state[2:0], position[31:0] |
| `probe3` | 65 | last interval volume[31:0], volume derivative[32:0] (signed) |
| `probe4` | 2 | req_valid, fault |

The VIO and ILA are clocked by the Ethernet IP's `tx_mii_clk_0`, so Hardware Manager only
sees them once the GT is running (the 156.25 MHz SFP reference clock must be present).

## Running the tests

Needs Verilator 5.x. On the Mac used for development the default compiler picks up broken
headers in `/usr/local/include`, so the script uses Homebrew LLVM clang++ by default:

```sh
bash fpga/scripts/run_all_tests.sh
# other compiler:     CXX=/path/to/clang++ bash fpga/scripts/run_all_tests.sh
# skip the QQQ day:   SIM_ARGS=+skip_real bash fpga/scripts/run_all_tests.sh
```

The script lints every module as top with `-Wall`, then the full hierarchy (`main` plus the
stubs), then builds and runs every `tb/tb_*.sv`. Any warning or failed check makes it fail.

Extra real-data runs (from `fpga/`, using a `tb_tracker_system` build):
`+open_ts=34200000000000 +expect_fault` opens the window at 09:30.

## Virtual FPGA

`sim/vfpga` runs `main.sv` unchanged in Verilator. A model of the Ethernet IP
([xxv_ethernet_vfpga.sv](sim/vfpga/xxv_ethernet_vfpga.sv)) makes the 156.25 MHz clock and hands
each XGMII word to [vfpga.cpp](sim/vfpga/vfpga.cpp), which bridges SFP 1 and SFP 2 to two
Linux TAP interfaces (`vfpga0`, `vfpga1`). `itch-replay` then runs its normal DPDK code against
them through `net_af_packet`, so the whole system can be tested without a NIC or a board.

```sh
fpga/sim/vfpga/build.sh                 # -> fpga/sim/vfpga/build/vfpga (Verilator --timing)
scripts/demo-virtual.sh                 # vFPGA + itch-replay + dashboard on the QQQ day
```

It simulates about 0.9 million cycles per second (about 170 times slower than the board), so
`itch-replay` is capped at 10,000 packets per second for it. Creating the TAPs needs
`CAP_NET_ADMIN`: `demo-virtual.sh` runs everything inside `unshare -rn` (a private network
namespace, no root needed). The build uses `INTERVAL_SHIFT=34 FILL_K=2` like
`tb_tracker_system` (override with `VFPGA_PARAMS`).

## Verified results

### Vivado (2026-12-10, Windows, Vivado 2026.1, free BASIC license)

Synthesis, implementation and `write_bitstream` complete with no errors and no license error
(build with the pre-filter and `msg_fifo`; the only critical warnings are the known
`IP_Flow 19-651` "unlicensed" ones). Storing `{in_table, idx}` in each hashmap entry took
`price_to_idx` out of stage S4: that path went from +0.035 ns (17 logic levels) in the
previous build to +1.225 ns (10 levels), and it is no longer in the top 10.

The worst path is now `eth_rx_mac`'s `m_tkeep` → the pre-filter's push range → the
byte-queue data in `udp_mold_parser`, 14 logic levels, +0.065 ns; all of the top 10 paths start
there. Adding `msg_fifo` made `udp_mold_parser`'s `m_tready` a register (the FIFO's
`!full`), which took the tracker's ready chain and the queue-enable path (+0.016 ns in the
previous build) out of the top 10. If a later build fails on the push path, the fix is to
register the record offset (`s_a`) a cycle early from the previous beat, not to add a stage on
the message path.

| Metric | Result |
|---|---|
| Setup slack (WNS) at 6.4 ns | +0.065 ns, 0 failing endpoints (worst path: `eth_rx_mac` → `udp_mold_parser` pre-filter push → queue data, 14 logic levels) |
| Hold slack (WHS) | +0.010 ns, 0 failing endpoints |
| LUTs | 48,267 (30%) |
| Flip-flops | 25,195 (7.7%) |
| UltraRAM | 36 (75%) |
| Block RAM tiles | 9 (2.5%; one is `msg_fifo`) |
| DSPs | 2 |
| GTY channels | 2 |

### Virtual FPGA (2026-12-10, WSL Ubuntu 26.04, Verilator 5.032, DPDK 25.11.3)

**Packed (default, with `msg_fifo`):** `--speed 0 --max-pps 1000 --open-at 11:30 --trade`
(12 messages per packet): 450502 records in 43407 packets, 3111 orders entered, 773 fills,
2338 cancels, no fault, ends LONG 100. With `--max-pps 10000` (one message per packet,
`--max-msgs 1`) on the same build: 2788 orders, 947 fills, no fault, as before the FIFO.
Before the FIFO, packing overran (`FC_OVERRUN`) even at 2 messages per packet.

**One message per packet (before packing became the default):**
The whole QQQ day through `itch-replay` (`--speed 0 --max-pps 10000 --open-at 11:30 --trade`)
and the virtual FPGA, RESET before the replay, with prebuilt OUCH frames: 450502 records,
2754 orders accepted, 941 fills (94100 shares), 1813 cancels, every FPGA frame's FCS good,
no fault; it ends LONG 100, like `tb_tracker_system`. ITCH packet received → first word of
the order: median 15 cycles, 90% 22, worst 38 (it was 40 / 45 / 71 before prebuilt frames). The counts differ from the testbench's because the host answers
after microseconds of wall time, not after a fixed number of cycles.

### SFP 2 link testbench (2026-12-10, WSL, Verilator 5.032)

`tb_sfp2_link`: 120 checks pass (drops of wrong port/IP/ethertype/short frames, HELLO, TRADE,
RESET, OUCH A/E/C to events, OUCH O/X frames with full Ethernet/IPv4/UDP/FCS checks,
telemetry fields, heartbeat, a burst of 6 orders, no FIFO overflow or underrun). Latency
checks: an order request reaches the wire (/S/ out of `sfp2_tx_cdc`) **6 cycles** later
(about 30 before frames were prebuilt), and an order that arrives during a telemetry frame
follows it with only the 2-word inter-frame gap. The rest of the suite
needs Verilator 5.054 (the testbenches use newer lint codes); re-run `run_all_tests.sh` with it.

### Simulation (2026-12-10, Verilator 5.054, macOS)

`scripts/run_all_tests.sh` (2026-12-10, Verilator 5.054, WSL) reported **ALL PASS (29 items)**:

| Item | Result |
|---|---|
| Lint `-Wall`, each of the 15 modules as top, plus `main` + stubs | 0 warnings each |
| tb_decision | 548 checks |
| tb_eth_rx_mac | 767 checks |
| tb_frontend (XGMII to MAC to mold to FIFO to core; 40 packed frames at line rate with re-centres) | 28 checks |
| tb_itch_parser | 202 checks |
| tb_level_book | 22953 checks |
| tb_msg_fifo (bypass, random valid/ready, full, drain, reset) | 44305 checks |
| tb_order_hashmap | 224629 checks |
| tb_queue_position | 155 checks |
| tb_sfp2_link | 120 checks |
| tb_spread_logger | 42 checks |
| tb_tracker_system (directed day + QQQ replay) | 54 checks |
| tb_udp_mold_parser (line-rate multi-message frames, pre-filter, whole-market stream, our R at every byte offset) | 17445 checks |
| tb_volume_tracker | 114 checks |
| shellcheck of the script | not installed in this WSL, so skipped (clean in earlier runs) |

**QQQ replay** (window opened at 11:30): 450502 records in 4093568 cycles, 226003 spread-log
rows, 3241 orders accepted, 883 fills (88300 shares), 2358 cancels, **no fault**. It ends
LONG 100 because the day's last sell never fills.

Same replay with `+open_ts=34200000000000 +expect_fault` (open at 09:30): `FC_EMPTY_SIDE` at
message ts 34328388060191 (09:32:08) after 71 orders and 17 fills, as expected for BX's thin
early book.

## Testbench choices

The handoff left these open.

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

- **Not yet run on the board.** The bitstream builds and meets timing, but it has not been
  loaded onto an AS02MC04 yet. The tightest setup margin is +0.065 ns (`udp_mold_parser` pre-filter push).
- **The host must answer within 100,000 cycles (640 us).** Otherwise `queue_position` raises
  `FC_ACK_TIMEOUT` or `FC_CLAIM_TIMEOUT`. `itch-replay` answers after `--drain-us` (20 us).
- **After RESET the FPGA is busy for 16,384 cycles** (hashmap sweep; 105 us on the board).
  ITCH that arrives meanwhile overruns (`FC_OVERRUN`). `itch-replay` waits 50 ms after
  sending RESET (the virtual FPGA needs about 19 ms of that).
- **With the default strategy timing BX's QQQ never trades** (see Testbench choices). The
  virtual FPGA builds with the testbench's values; the bitstream keeps the defaults, which
  are meant for the busier Nasdaq main market. Both are `main.sv` parameters.
- **Dense multi-message MoldUDP frames of our stock.** Two things can back up the front
  end. (1) The tracker stalls (a level-window re-centre holds about 70 cycles). Without a
  FIFO this overran even at 2 messages per packet on the virtual FPGA, so `msg_fifo` (4 KB,
  not in the handoff) now sits between the parser and the tracker. `tb_frontend` sends 40
  back-to-back frames of 12 messages with a re-centre every 4th frame: no fault with the
  FIFO, `FC_OVERRUN` without it. A re-centre on *every* frame is more than the tracker can
  sustain at line rate and still overruns once the FIFO is full. (2) Realigning a message
  takes ceil(L/8) output beats for (L+2)/8 input beats. The 128-byte queue absorbs 12 of
  *our* messages per frame (or S/R) in any mix, even in back-to-back minimum-gap frames;
  14 H messages per frame back to back overrun. Other stocks' messages are dropped by the
  pre-filter before the queue and cost only their input beats, so a whole-market feed
  (`itch-replay --no-filter`, 64 messages per packet) is fine (`tb_udp_mold_parser` runs 50
  such packets at line rate). `itch-replay` never puts more than 12 kept messages in one
  packet (`REPLAY_FPGA_KEEP_MAX`), whatever `--max-msgs` says. A real exchange feed could.
- **The pre-filter learns the locate from the R message.** Before the R for `SYMBOL` it
  passes only S and R. A mid-day start (`itch-replay --start-at`) still sends every R, so
  the locate is learnt; the orders placed before the start time are missing (see
  [docs/protocol.md](../docs/protocol.md), "Starting mid-day").
- **The handoff's "2 cycles apart" claim for the hashmap does not hold.** The real
  read-to-delta latency is 6 edges; forwarding covers back-to-back ops 1 to 5 cycles apart.
- **09:30 open on BX:** QQQ faults with `FC_EMPTY_SIDE` at 09:32:08 (measured above). AAPL
  faults at the open itself (reported during development, not re-run).
