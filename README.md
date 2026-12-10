# NASDAQ on Kintex

An FPGA market-data tracker for one NASDAQ stock, fed by a DPDK host that replays real
TotalView-ITCH 5.0 data over 10G Ethernet.

- **FPGA** ([`fpga/`](fpga/)): SystemVerilog for the Alibaba Cloud AS02MC04 board (AMD Kintex
  UltraScale+ XCKU3P). It parses ITCH from MoldUDP64 packets, rebuilds the book, tracks our
  queue position and the traded volume, and decides when to buy and sell (one stock, long only).
  Its orders go out as OUCH 5.0 over UDP on SFP 2, with telemetry and a control channel.
- **Host** ([`projects/itch-replay/`](projects/itch-replay/)): a DPDK C program on a ConnectX-4 Lx
  NIC that streams a recorded (or raw NASDAQ) ITCH day to the FPGA and plays the exchange
  that answers its orders.
- **Dashboard** ([`projects/dashboard/`](projects/dashboard/)): a web GUI to load files, control
  the replay and the FPGA, watch both streams, and chart the FPGA's orders and position.
- **Virtual FPGA** ([`fpga/sim/vfpga/`](fpga/sim/vfpga/)): the same RTL in Verilator behind two
  network interfaces, so the whole system runs with no NIC and no board.

![FPGA block diagram: SFP 1 front end, volume and spread trackers, decision, and the SFP 2 OUCH link](docs/img/fpga-block-diagram.svg)

The host PC runs `itch-replay` (DPDK): NIC port 0 streams ITCH into SFP 1, and port 1 talks
OUCH, telemetry and control with SFP 2. The dashboard drives `itch-replay` from a browser.
Message formats: [docs/protocol.md](docs/protocol.md).

## Status

| Part | State |
|---|---|
| FPGA, simulation | All Verilator tests pass, including a full-day QQQ replay |
| FPGA, Vivado | Bitstream builds on the free license and meets timing at 156.25 MHz |
| FPGA, hardware | Not yet run on the board (bring-up: [docs/BRINGUP.md](docs/BRINGUP.md)) |
| OUCH over SFP 2 | Built with prebuilt frames and a cut-through clock crossing; 120-check testbench passes; in the bitstream |
| Host (itch-replay) | 111 unit checks pass; full QQQ day runs against the virtual FPGA (~2,700 orders, ~940 fills, no fault); not yet run on the NIC |
| Dashboard | Works live against the virtual FPGA and in demo mode |

## Results

### Latency: ITCH in → OUCH order out

Measured in clock cycles (6.4 ns each) on the virtual FPGA over the full QQQ day, at the
Ethernet IP's XGMII interface. It covers all of our RTL; the Ethernet IP and transceivers
(PCS/PMA, GT) on each side are not modelled and add to this on the board.

| From → to | Median | 90% | Worst |
|---|---|---|---|
| ITCH packet fully received → first word of the order | **15 cycles (96 ns)** | 22 (141 ns) | 38 (243 ns) |
| First word of the ITCH packet → first word of the order | 31 cycles (198 ns) | 36 (230 ns) | 52 (333 ns) |
| Exchange reply received → next order (e.g. sell after a fill) | 21 cycles (134 ns) | 29 (186 ns) | 33 (211 ns) |

The two rows differ only in where the clock starts: the last XGMII word of the ITCH frame,
or its first. **The receive path does not buffer frames.** `eth_rx_mac` holds back a single
word (to strip the FCS) and `udp_mold_parser` hands each ITCH message on as soon as its last
byte is in (through `msg_fifo`, which passes it straight on when empty), so a message is parsed and acted on while the rest of its packet is still
arriving. The FCS is checked at the end of the frame, after the message may already have been
acted on; a bad FCS latches the `FC_BAD_CRC` fault, which stops trading. The ~16 cycles
between the rows are therefore the frame's own transfer time on the wire: the 64-byte
Ethernet/IPv4/UDP/MoldUDP64 header (8 words) plus the messages ahead of the one that
triggered the order.

Of the 15 cycles, 6 are the transmit side (`tb_sfp2_link` checks it: order request → /S/ on
the wire); the rest is receive, parsing, the hashmap pipeline, the book and the decision.
OUCH frames are prebuilt (header checksums and the first word's CRC kept ready, the rest of
the CRC computed while the frame goes out) and the SFP 2 clock crossing is cut-through; before
that the median was 40 cycles (256 ns). The tail comes from orders waiting behind a telemetry
frame on SFP 2's shared transmitter. Orders go before telemetry only at frame boundaries:
a telemetry frame is sent each time the spread or our queue position changes, and one that
has started is always finished (13 words + 2 idle). On hardware the real XPM FIFO reports its
fill level a few cycles late, which adds a few cycles that the simulation model does not show.

What the board adds on top: the Ethernet IP is used in **PCS/PMA-only** mode (64-bit XGMII,
no AMD MAC, no license). Both MACs are our own RTL (`eth_rx_mac` receives, `sfp2_tx` builds
and encodes whole frames), so the remaining IP latency is the PCS/PMA and the GT
transceivers on each side.

Clocking: every user flip-flop, including both receive paths, runs on one clock
(`tx_mii_clk_0`, 156.25 MHz); the IP's receive elastic buffers absorb the recovered clocks.
The only clock crossing outside the IP is SFP 2's transmit path (`sfp2_tx_cdc`, XPM FIFO,
same frequency, unknown phase).

### Timing and size (Vivado 2026.1, XCKU3P -1E, 156.25 MHz)

| | |
|---|---|
| Setup slack (WNS) / hold slack (WHS) | +0.065 ns / +0.010 ns, 0 failing endpoints |
| LUTs / flip-flops | 48,267 (30%) / 25,195 (7.7%) |
| UltraRAM / BRAM tiles / DSPs | 36 (75%) / 9 (8 + `msg_fifo`) / 2 |
| Worst path | `eth_rx_mac` output (`m_tkeep`) → `udp_mold_parser` pre-filter push range → byte-queue data, 14 logic levels, +0.065 ns. All of the top 10 paths start there |
| Earlier builds | Pre-filter queue enables (`rem` → `q` CE) at +0.016 ns before `msg_fifo`, which cut the tracker's ready path off from the queue; before that the `sfp2_tx` CRC (+0.027 ns) and the mini array → queue enables (+0.235 ns). None is in the top 10 now |
| Former critical path | `order_hashmap` S4 → S5: was +0.035 ns with 17 logic levels (8 carry chains) when it converted the stored price to a book index (`price_to_idx`: subtract, ×5243 multiply, range check) on every lookup. The index is now stored in the entry at insert, and the path is at +1.225 ns with 10 levels |

The margin is still thin, but no longer in one place: the top paths move by a few tenths of
a nanosecond from build to build as placement changes. The design meets timing with 0
failing endpoints; a path that fails in a future build is a placement problem first, not a
reason to add pipeline stages that cost latency.

### Virtual trading day (QQQ, 2019-12-30, bundled BX file)

`scripts/demo-virtual.sh --cli`: about 450,000 ITCH records, packed up to 12 per MoldUDP64
packet (the default) at 1,000 packets/s, in ~45 s: ~3,100 orders, ~770 fills, ~2,300
cancels, no fault, ending long 100 shares. Trading opens at 11:30 (the BX file has no
opening cross, so `--open-at` injects one). With one message per packet (`--max-msgs 1
--max-pps 10000`) the same day gives ~2,790 orders and ~950 fills: the strategy reacts to
the order the messages arrive in, and packing changes when the exchange's answers land.

**P&L: about −$510 for the day** (≈ −0.66¢ per share filled; −$575 with one message per
packet), cash plus the 100 shares held at the last mid price, and that is under **perfect
conditions**. The simulated exchange has no latency (the replay pauses while each order is
answered, so it joins the queue at the instant the FPGA decides), cancels take effect at
once, orders fill whole, our trades do not move the market, and there are no fees or
rebates. The loss comes from the decision rule, not the hardware: resting orders get filled
just before the price moves against them (adverse selection), wins stop at about 2¢ a share
while losses run further, and about 10% of orders are priced at the far side of the spread.
The strategy parameters (`INTERVAL_SHIFT=34`, `FILL_K=2`) were chosen only so it trades on
this file; the project demonstrates the datapath, not a profitable strategy.

## Optimizations

The design handoff in [master-prompt/](master-prompt/) asks for the simplest design that works:
"correct and readable beats fast or clever", no extra buffering or memories, and no new
structures without approval. The block structure still follows its two diagrams (block
overview and per-message datapath) one to one: front end → volume tracker and spread
tracker (hashmap, level table, level window, mini array, position counters, gen counter) →
decision → OUCH. The one structural addition is the approved move of OUCH from a testbench
model into hardware on SFP 2 (`sfp2_rx`, `sfp2_tx`, `sfp2_tx_cdc`, plus telemetry and control).

### Changes made

In the places listed below we went past "simplest" to make the design fast enough. Each
one is explained for a reader who knows digital logic (registers, combinational logic,
clocks) but not this project.

Two ideas come up in every item:

- **Clock period.** Everything runs on one 156.25 MHz clock, so each clock cycle lasts
  6.4 ns. A signal leaving a register has to get through all the logic gates in its path and
  reach the next register within those 6.4 ns. The slowest such path is the *critical path*,
  and *slack* is how much time is left over on it. Negative slack means the chip may compute
  wrong values, so the design does not "meet timing".
- **Latency vs. timing.** Adding a register in the middle of a long path (*pipelining*)
  fixes timing, but every added register makes the answer one cycle (6.4 ns) later. In a
  trading system both matter: we want short paths *and* few cycles.

| # | Change | Plan said | Why it was needed |
|---|---|---|---|
| 1 | **Hashmap entries also store the price's book index** (`order_hashmap`, 146 → 157 bits per entry) | Entry = valid, ref, price, shares, side, gen (146 bits) | To update the book, a cancel or execution needs its order's *row number* in the level table, `((price − OPEN_PRICE) × 5243) >> 19`. The design used to compute it on every lookup, in the same cycle as reading the entry, picking the matching way and subtracting shares. That subtract, multiply and compare chain was the critical path, with only 0.035 ns of slack. The table's base price is fixed when the FPGA is built, so an order's row never changes. Now it is computed once, when the order is added (in a cycle with time to spare), and stored next to the price. Lookups just read it. It costs no extra cycles and no extra UltraRAM: the wider rows still fit the same 36 blocks. |
| 2 | **A deeper hashmap pipeline with wider forwarding** (`order_hashmap`) | Lookup "about 3 cycles"; forward from refs still in the pipeline | The hashmap is 36 UltraRAM blocks chained together, and the chain is too long to read in one 6.4 ns cycle. The read gets 3 cycles, with registers along the chain, and the 64-bit tag compares get their own register stage. A deeper pipeline means more operations are in flight at once, so a message can read a row that an earlier message hasn't written back yet. Forwarding fixes that: each operation is checked against the 5 operations just ahead of it (a 3-entry history of written rows, the row being written now, and, one stage later, the operation directly in front) and takes the newest data. Without it, an add followed quickly by a cancel would read stale data. |
| 3 | **A register byte queue between the header parser and the message splitter** (`udp_mold_parser`, 128 bytes) | No extra buffering, no input FIFO | One packet holds many ITCH messages, and each message is re-aligned so its first byte sits in byte 0 of a 64-bit word. A short message can need more output words than input words, so the output side falls behind. The 128-byte queue absorbs that backlog. It also lets the next packet's header be read while the last messages of the previous packet are still going out. Without it, busy stretches of the real feed would overflow the input and fault the design. |
| 4 | **Prebuilt OUCH frames** (`sfp2_tx`) | (OUCH was a testbench model) | An Ethernet/IP/UDP frame needs an IP header checksum and a 32-bit CRC. Computing them after the order decision would add cycles before the first byte could go out. Almost everything in the frame is known in advance: the addresses, the next packet ID and the first 8 bytes. So the checksums for the next Enter and Cancel frames are kept ready in registers. The CRC for the rest of the frame runs one word ahead of the words being sent, so it is ready exactly when the last data word goes out. |
| 5 | **Orders skip the send queue when it is empty** (`sfp2_tx`) | (new hardware) | Writing an order into a queue and reading it back costs a cycle. When the queue is empty, the order goes straight from the decision logic into the frame builder. |
| 6 | **A cut-through clock crossing** (`sfp2_tx_cdc`) | One XPM async FIFO for SFP 2's transmit side | SFP 2's transmitter runs on its own clock: the same frequency as ours, but with an unknown phase. Crossing between clocks safely needs a FIFO. The simple way is *store-and-forward*: wait until the whole frame is in the FIFO, then send it. Our frames are written one word per cycle with no gaps, and both clocks run at exactly the same rate. So the reader starts once 4 words are in, and from then on the writer stays 4 words ahead. If the FIFO ever ran dry mid-frame, the frame is ended with an error code (the receiving NIC drops it) and counted, rather than sending a corrupt frame. |
| 7 | **A pre-filter in front of the byte queue** (`udp_mold_parser`) | The host sends only our stock's messages; `itch_parser` drops the rest | The real NASDAQ feed carries every stock, about 8,000 of them, and only a small fraction of its messages are ours. Change 3's queue is filled faster than it drains when many messages arrive back to back, so a whole-market packet of 64 short messages would overflow it. The pre-filter reads each message's 2-byte length, type and stock number as the bytes arrive and puts only our stock's messages (plus the system and stock-directory messages) into the queue. Other stocks' messages cost only the cycles their bytes take on the wire, so they let the queue drain instead of filling it. It learns our stock number from the stock-directory (`R`) message the same way `itch_parser` does. This needs no FIFO and adds no cycles for our messages: the queue is unchanged, and a message waits at most one cycle for its keep-or-drop decision, only when its first bytes straddle two words. It lets the host replay the unfiltered market (`itch-replay --no-filter`). |
| 8 | **An input FIFO between the parser and the tracker** (`msg_fifo`, 4 KB of block RAM) | No input FIFO | The tracker sometimes cannot take a message for a while: when the best price moves near the edge of its 32-price window, it pauses about 70 cycles to shift the window. Messages keep arriving at full speed meanwhile. With one message per packet, the next packet's 64-byte header bought enough time, but a real feed packs many messages per packet, and then those pauses overflowed the parser's 128-byte queue and stopped trading (`FC_OVERRUN`), even at 2 messages per packet. The FIFO is a waiting line for messages: it soaks up the pauses and drains as soon as the tracker is ready. When it is empty, a message goes straight through in the same cycle, so it adds no latency in the normal case. It also helped timing: the tracker's ready signal used to ripple all the way back into the parser's queue in one cycle, and now it stops at the FIFO. |

Changes 4–6 together brought the median ITCH-to-order latency from 40 cycles (256 ns) to
15 cycles (96 ns). Change 1 is a timing change: it adds no cycles and frees the critical
path. Changes 7 and 8 are throughput changes: they let the unfiltered, packed feed in
without adding cycles for our messages. Register stages on wide compares, the `FILL_K × last` multiply and the resets are not
listed: the handoff's coding rules ask for them.

Ideas that were checked against the RTL and **not** made, with the reasons, are in
[master-prompt/LATENCY_CHANGES.md](master-prompt/LATENCY_CHANGES.md).

## Repository layout

```
.
├── fpga/            FPGA design: RTL, testbenches, Vivado scripts, bitstream  → fpga/README.md
├── projects/
│   ├── itch-replay/ DPDK ITCH replay + simulated OUCH exchange              → its docs/README.md
│   └── dashboard/   web GUI (python3 server.py, open http://localhost:8080)
├── scripts/         demo-virtual.sh: the whole system on the virtual FPGA
├── Installation/    sets up a Linux machine (DPDK, mlx5, Verilator)          → Installation/README.md
├── docs/            BRINGUP, wire protocol, DPDK user guide, coding standards, proposal, presentation
├── EddieXia/        project slides and an independent order book reference check  → EddieXia/README.md
└── master-prompt/   design spec: the FPGA handoff PDF, ITCH/MoldUDP64/OUCH/SoupBinTCP specs, board XDC
```

## Quick start

### Build the FPGA bitstream (Windows or Linux, Vivado 2026.1)

```sh
vivado -mode batch -source fpga/vivado/create_project.tcl
```

Then open `fpga/vivado/build/tracker.xpr` and click **Generate Bitstream**. A ready-made
bitstream and probes file from the last verified build are in
[`fpga/vivado/bitstream/`](fpga/vivado/bitstream/). Details, debug probes and expected
warnings: [fpga/README.md](fpga/README.md).

### Run the FPGA tests (Verilator 5.054)

```sh
bash fpga/scripts/run_all_tests.sh
```

### Set up the DPDK host (Ubuntu)

```sh
cd Installation
./install.sh --dry-run     # see what it will do
./install.sh
./verify.sh --full         # should end with "All checks passed."
```

`install.sh` also builds Verilator 5.054, itch-replay and the virtual FPGA. Then:

```sh
scripts/demo-virtual.sh          # whole system, no hardware: open http://localhost:8080
```

On hardware, follow [docs/BRINGUP.md](docs/BRINGUP.md).

### Look at the dashboard on any machine (Python 3 only)

```sh
python3 -I projects/dashboard/server.py --demo projects/dashboard/demo/qqq-virtual-20191230.jsonl.gz
```

## Hardware

| Item | Choice |
|---|---|
| FPGA board | Alibaba Cloud AS02MC04, XCKU3P-FFVB676-1-E |
| Link | 10GBASE-R: SFP 1 = ITCH in, SFP 2 = OUCH 5.0, telemetry and control over UDP |
| Host NIC | NVIDIA/Mellanox ConnectX-4 Lx, DPDK |
| Programming | JTAG cable with Vivado Hardware Manager |

## Documentation

| Document | What it covers |
|---|---|
| [docs/BRINGUP.md](docs/BRINGUP.md) | Install → virtual demo → cabling → first replay on hardware, plus a debugging table |
| [docs/protocol.md](docs/protocol.md) | Every message between host and FPGA, and the dashboard API |
| [projects/itch-replay/docs/README.md](projects/itch-replay/docs/README.md) | Host program: options, raw NASDAQ files |
| [fpga/README.md](fpga/README.md) | FPGA modules, building, programming, debug probes, test results, limitations |
| [fpga/docs/interfaces.md](fpga/docs/interfaces.md) | Port lists and stream rules between FPGA modules |
| [master-prompt/](master-prompt/) | The FPGA design handoff and the protocol specs |
| [docs/user-guide.md](docs/user-guide.md) | Building, running and debugging the DPDK projects |
| [docs/how-it-works.md](docs/how-it-works.md) | Why the DPDK setup is built the way it is |
| [docs/SoCET-Project-Proposal.pdf](docs/SoCET-Project-Proposal.pdf) | Original project proposal |
| [docs/presentation.html](docs/presentation.html) | Interactive project presentation (open in a browser) |
| [EddieXia/README.md](EddieXia/README.md) | Slide deck (PowerPoint) and a Python order book reference model with its comparison testbench |
