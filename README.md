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

```mermaid
flowchart LR
  subgraph host["Host PC (DPDK, ConnectX-4 Lx)"]
    dash["dashboard (browser)"] <--> replay["itch-replay + exchange"]
  end
  subgraph fpga["AS02MC04 (XCKU3P)"]
    eth["10GBASE-R PCS/PMA"] --> mac["MAC + UDP/MoldUDP64"] --> parse["ITCH parser"]
    parse --> book["order hashmap + level book"] --> dec["queue position, volume, decision"]
    dec --> ouch["OUCH + telemetry TX / RX"]
  end
  replay -- "port 0 → SFP 1: ITCH in MoldUDP64, UDP 12345" --> eth
  ouch <-- "SFP 2 ↔ port 1: OUCH 5.0, telemetry, control (UDP)" --> replay
  jtag["Vivado Hardware Manager (JTAG)"] -. "VIO control, ILA capture" .-> dec
```

## Status

| Part | State |
|---|---|
| FPGA, simulation | All Verilator tests pass, including a full-day QQQ replay |
| FPGA, Vivado | Bitstream builds on the free license and meets timing at 156.25 MHz |
| FPGA, hardware | Not yet run on the board (bring-up: [docs/BRINGUP.md](docs/BRINGUP.md)) |
| OUCH over SFP 2 | Built, 114-check testbench passes, included in the bitstream |
| Host (itch-replay) | 111 unit checks pass; full QQQ day runs against the virtual FPGA (~2,700 orders, ~940 fills, no fault); not yet run on the NIC |
| Dashboard | Works live against the virtual FPGA and in demo mode |

## Repository layout

```
.
├── fpga/            FPGA design: RTL, testbenches, Vivado scripts, bitstream  → fpga/README.md
├── projects/
│   ├── itch-replay/ DPDK ITCH replay + simulated OUCH exchange              → its docs/README.md
│   └── dashboard/   web GUI (python3 server.py, open http://localhost:8080)
├── scripts/         demo-virtual.sh: the whole system on the virtual FPGA
├── Installation/    sets up a Linux machine (DPDK, mlx5, Verilator)          → Installation/README.md
├── docs/            BRINGUP, wire protocol, DPDK user guide, coding standards, proposal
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
