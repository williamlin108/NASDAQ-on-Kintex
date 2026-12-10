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

Of the 15 cycles, 6 are the transmit side (`tb_sfp2_link` checks it: order request → /S/ on
the wire); the rest is receive, parsing, the hashmap pipeline, the book and the decision.
OUCH frames are prebuilt (header checksums and the first word's CRC kept ready, the rest of
the CRC computed while the frame goes out) and the SFP 2 clock crossing is cut-through; before
that the median was 40 cycles (256 ns). The tail comes from orders waiting behind a telemetry
frame on SFP 2's shared transmitter. On hardware the real XPM FIFO reports its fill level a
few cycles late, which adds a few cycles that the simulation model does not show.

### Timing and size (Vivado 2026.1, XCKU3P -1E, 156.25 MHz)

| | |
|---|---|
| Setup slack (WNS) / hold slack (WHS) | +0.035 ns / +0.013 ns |
| LUTs / flip-flops | 45,455 (28%) / 24,488 (7.5%) |
| Critical path | `order_hashmap` stage S4 → S5: pick the matching way, read its stored price, convert price → book index (`price_to_idx`: subtract the open price and range-check). 17 logic levels (8 carry chains) |
| Next worst | `queue_position` mini array → MoldUDP64 input register enables (+0.079 ns) |
| OUCH transmit (`sfp2_tx`) | +0.417 ns: prebuilding the frames added no critical logic |

The margin is thin: the hashmap path moves between about +0.03 and +0.14 ns from build to
build as placement changes. Moving `price_to_idx` out of stage S4 would give it room.

### Virtual trading day (QQQ, 2019-12-30, bundled BX file)

`scripts/demo-virtual.sh --cli`: about 450,000 ITCH records in ~50 s, ~2,750 orders, ~940
fills, ~1,800 cancels, no fault, ending long 100 shares. Trading opens at 11:30 (the BX
file has no opening cross, so `--open-at` injects one).

**P&L: about −$570 for the day** (≈ −0.6¢ per share traded), and that is under **perfect
conditions**. The simulated exchange has no latency (the replay pauses while each order is
answered, so it joins the queue at the instant the FPGA decides), cancels take effect at
once, orders fill whole, our trades do not move the market, and there are no fees or
rebates. The loss comes from the decision rule, not the hardware: resting orders get filled
just before the price moves against them (adverse selection), wins stop at about 2¢ a share
while losses run further, and about 10% of orders are priced at the far side of the spread.
The strategy parameters (`INTERVAL_SHIFT=34`, `FILL_K=2`) were chosen only so it trades on
this file; the project demonstrates the datapath, not a profitable strategy.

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
