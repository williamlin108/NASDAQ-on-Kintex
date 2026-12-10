# NASDAQ on Kintex

An FPGA market-data tracker for one NASDAQ stock, fed by a DPDK host that replays real
TotalView-ITCH 5.0 data over 10G Ethernet.

- **FPGA** ([`fpga/`](fpga/)): SystemVerilog for the Alibaba Cloud AS02MC04 board (AMD Kintex
  UltraScale+ XCKU3P). It parses ITCH from MoldUDP64 packets, rebuilds the book, tracks our
  queue position and the traded volume, and decides when to buy and sell (one stock, long only).
- **Host** ([`projects/itch-replay/`](projects/itch-replay/)): a DPDK C program on a ConnectX-4 Lx
  NIC that streams a recorded ITCH day to the FPGA and runs a simulated OUCH exchange.

```mermaid
flowchart LR
  subgraph host["Host PC (DPDK, ConnectX-4 Lx)"]
    replay["itch-replay"]
  end
  subgraph fpga["AS02MC04 (XCKU3P)"]
    eth["10GBASE-R PCS/PMA"] --> mac["MAC + UDP/MoldUDP64"] --> parse["ITCH parser"]
    parse --> book["order hashmap + level book"] --> dec["queue position, volume, decision"]
  end
  replay -- "port 0 → SFP 1: ITCH in MoldUDP64, UDP 12345" --> eth
  jtag["Vivado Hardware Manager (JTAG)"] -. "VIO control, ILA capture" .-> dec
```

## Status

| Part | State |
|---|---|
| FPGA, simulation | All Verilator tests pass, including a full-day QQQ replay |
| FPGA, Vivado | Bitstream builds on the free license and meets timing at 156.25 MHz |
| FPGA, hardware | Not yet run on the board |
| Host replay | Protocol engine unit-tested; not yet run against the board |
| Orders to an exchange | Simulation only: the hardware OUCH path is not built, so the board demo is tracking only |

## Repository layout

```
.
├── fpga/            FPGA design: RTL, testbenches, Vivado scripts, bitstream  → fpga/README.md
├── projects/
│   └── itch-replay/ DPDK ITCH replay + simulated OUCH exchange              → its docs/README.md
├── Installation/    sets up a Linux machine for DPDK + Mellanox development  → Installation/README.md
├── docs/            DPDK user guide, how it works, coding standards, project proposal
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

### Run the FPGA tests (Verilator 5.x)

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

Then build and run `itch-replay` as described in the [DPDK user guide](docs/user-guide.md)
and [itch-replay's README](projects/itch-replay/docs/README.md).

## Hardware

| Item | Choice |
|---|---|
| FPGA board | Alibaba Cloud AS02MC04, XCKU3P-FFVB676-1-E |
| Link | 10GBASE-R on SFP 1 (ITCH in). SFP 2 is reserved for OUCH and currently sends idle. |
| Host NIC | NVIDIA/Mellanox ConnectX-4 Lx, DPDK |
| Programming | JTAG cable with Vivado Hardware Manager |

## Documentation

| Document | What it covers |
|---|---|
| [fpga/README.md](fpga/README.md) | FPGA modules, building, programming, debug probes, test results, limitations |
| [fpga/docs/interfaces.md](fpga/docs/interfaces.md) | Port lists and stream rules between FPGA modules |
| [master-prompt/](master-prompt/) | The FPGA design handoff and the protocol specs |
| [docs/user-guide.md](docs/user-guide.md) | Building, running and debugging the DPDK projects |
| [docs/how-it-works.md](docs/how-it-works.md) | Why the DPDK setup is built the way it is |
| [docs/SoCET-Project-Proposal.pdf](docs/SoCET-Project-Proposal.pdf) | Original project proposal |
