# Bring-up: from a fresh Linux install to the FPGA trading on real hardware

Written for an agent (or a person) with **no earlier context**. Do the steps in order; each
ends with what you should see. If a step's result differs, stop and use the
[debugging table](#debugging-table) before going on.

The machine: the DPDK host is the user's dual-boot PC (Ubuntu 26.04 side), with a
ConnectX-4 Lx dual-port 10G NIC and the AS02MC04 FPGA board (XCKU3P) on JTAG. Facts about
the reference install are in [this-machine.md](this-machine.md); PCI addresses can differ,
so always check them (step 1).

```mermaid
flowchart LR
  subgraph host["Host PC: Ubuntu, DPDK"]
    dash["dashboard<br/>server.py :8080"] <-- "Unix socket<br/>JSON lines" --> replay["itch-replay"]
  end
  subgraph fpga["AS02MC04 (XCKU3P)"]
    sfp1["SFP 1"] --> core["ITCH parser → book → queue/volume → decision"]
    core --> sfp2["SFP 2"]
    sfp2 --> core
  end
  replay -- "NIC port 0: ITCH in MoldUDP64 (UDP 12345)" --> sfp1
  sfp2 -- "OUCH Enter/Cancel (4000→4001), telemetry (4002)" --> replay
  replay -- "OUCH Accepted/Executed/Canceled, control (4003)" --> sfp2
  browser["browser"] --> dash
```

Wire protocol: [protocol.md](protocol.md). FPGA design: [../fpga/README.md](../fpga/README.md).
Host program: [../projects/itch-replay/docs/README.md](../projects/itch-replay/docs/README.md).

## Rules

- Never run DPDK programs with `sudo`; use `./run` or `~/.local/bin/dpdk-run` ([user guide](user-guide.md)).
- Never install MLNX_OFED/DOCA and never bind the mlx5 ports to vfio ([../Installation/AGENTS.md](../Installation/AGENTS.md)).
- Steps that need `sudo` ask for the user's password. If `sudo -n true` fails, ask the user to
  run that command themselves (in Claude Code: `! <command>`).
- Follow [coding-standards.md](coding-standards.md) for any code change.

## 1. Install

```sh
git clone git@github.com:williamlin108/NASDAQ-on-Kintex.git ~/NASDAQ-on-Kintex
cd ~/NASDAQ-on-Kintex/Installation
./install.sh --dry-run       # read what it will do
./install.sh                 # asks for sudo; idempotent, safe to re-run
./verify.sh --full
```

`install.sh` installs DPDK 25.11, rdma-core, hugepages, the `dpdk-run` launcher, zlib, the
Verilator build tools, builds **Verilator 5.054** into `~/.local` (the Ubuntu package is too
old for the testbenches; takes ~10 min), builds `itch-replay` and runs its unit tests, and
builds the virtual FPGA.

**Expect:** `verify.sh` ends with `All checks passed.` (WARN lines for Verilator are allowed only
if you skipped it with `--no-verilator`). Then find the NIC ports:

```sh
lspci -D | grep -i mellanox        # e.g. 0000:85:00.0 and 0000:85:00.1
```

If the addresses differ from `-a 85:00.0` / `-a 85:00.1` in
`projects/itch-replay/eal.conf`, edit those two lines.

## 2. Tests without hardware

```sh
cd ~/NASDAQ-on-Kintex
meson test -C projects/itch-replay/build --print-errorlogs      # host unit tests
bash fpga/scripts/run_all_tests.sh   # every FPGA testbench (the QQQ day takes the longest)
```

**Expect:** `test-host` passes (125 checks); `run_all_tests.sh` ends with all testbenches PASS
and no warnings.

## 3. Virtual demo (no NIC, no board)

The virtual FPGA is the real RTL compiled with Verilator, talking to `itch-replay` through two
Linux TAP interfaces, so the whole system runs on any Linux box:

```sh
scripts/demo-virtual.sh --cli      # whole QQQ day, about 1 min, prints a summary
scripts/demo-virtual.sh            # same, driven from the dashboard at http://localhost:8080
```

In the dashboard press **Start**, then **Trading ON**.

**Expect** (CLI summary, numbers vary by a few %): ~450,502 ITCH records, ~2,700 orders
("enters"), ~940 fills, ~1,750 cancels, `ignored 0`, position 100 sh, no fault, telemetry
~220,000 frames. The P&L is $0 until 11:30 ITCH time (the bundled BX file has no opening
cross, so `--open-at 11:30` opens trading then) and ends around −$570: the strategy
parameters are toys, not a profitable strategy.

The virtual FPGA uses `INTERVAL_SHIFT=34, FILL_K=2` (as the full-day testbench does). The real
bitstream uses the RTL defaults `20` / `4`, which do not trade on the bundled file. See
"Known limitations" in [../fpga/README.md](../fpga/README.md).

## 4. Cable and program the board

| NIC port | DPDK port | FPGA | Carries |
|---|---|---|---|
| Port 0 (`85:00.0`) | 0 | **SFP 1** | ITCH in |
| Port 1 (`85:00.1`) | 1 | **SFP 2** | OUCH both ways, telemetry, control |

Use 10G SFP+ modules or DAC cables (10GBASE-R). Swapped cables are the most common mistake;
`--port-itch` / `--port-ouch` swap them in software.

Programming is done from Vivado Hardware Manager on any machine with the JTAG cable
(Windows works; the clone FTDI cable needs FTDI driver 2.12.28; 2.12.36 fails with "Code 10"):

1. **Open Target → Auto Connect**, **Program Device** with `fpga/vivado/bitstream/main.bit`
   and `main.ltx`.
2. Without a 156.25 MHz SFP reference clock the VIO/ILA do not appear; that is normal before the GT runs.

**Expect, LEDs** (no fault): **H** blinks (clock running), **R** off once SFP 1 has link,
`SFP_1_LED` and `SFP_2_LED` on (block lock). All seven user LEDs blinking together = a fault
(read the code in the VIO or the dashboard).

Link check from the host (no FPGA traffic needed):

```sh
cd projects/itch-replay && ./run       # prints "port 0: ... link up" and "port 1: ... link up"
```

## 5. First replay on hardware

```sh
cd ~/NASDAQ-on-Kintex/projects/itch-replay
./run -- --file ../../fpga/tb/data/20191230_QQQ.itch --open-at 11:30 --trade --max-pps 100000
```

`itch-replay` sends HELLO (the FPGA learns the host's MAC/IP from it; there is no ARP), RESET,
waits 50 ms, streams the day and answers every OUCH order.

**Expect:** the summary shows `Telemetry: N frames` with N > 0 (SFP 2 works both ways) and no
fault. With the bitstream's default parameters there may be **0 orders**: that is the known
parameter limitation above, not a link problem. To see trading on hardware, rebuild the
bitstream with `INTERVAL_SHIFT=34`, `FILL_K=2` (generics of `main`) or use a full NASDAQ day.

Then the dashboard (same commands, service mode):

```sh
./run -- --ctl /tmp/itch-replay.sock &
python3 -I ../dashboard/server.py           # http://localhost:8080
```

Real NASDAQ files: download `MMDDYYYY.NASDAQ_ITCH50.gz` from NASDAQ's sample data
(emi.nasdaq.com/ITCH/Nasdaq ITCH/) into `~/itch/`, then **Import raw** in the dashboard (or
`build/itch-filter`). The ticker must match the bitstream's `SYMBOL` (QQQ). To send the
unfiltered market instead, load the raw file with `--no-filter` (dashboard: **Whole market**)
and the FPGA's pre-filter drops the other stocks; to start mid-day use `--start-at HH:MM`
(dashboard: **Start at**). Both are described in `docs/protocol.md`; a whole day of the whole
market needs its uncompressed size in RAM, so replay a window.

## Debugging table

| Symptom | Check | Fix |
|---|---|---|
| `./run`: no ports / `EAL: ... mlx5` errors | `./verify.sh`, `lspci -D \| grep -i mellanox` | Fix `-a` lines in `eal.conf`; see [../Installation/PITFALLS.md](../Installation/PITFALLS.md) |
| Port `link down` | Cable/module, FPGA programmed? `SFP_x_LED` | Reseat; 10G modules only; the board needs its SFP reference clock |
| Telemetry 0 frames | Is port 1 cabled to SFP 2? `--events` shows `ctrl` sent? | Swap cables or `--port-itch 1 --port-ouch 0`; check `--fpga-mac`/`--fpga-ip` |
| Fault `SEQ_GAP` | MoldUDP64 sequence skipped | Packets dropped on SFP 1: lower `--max-pps`, check TX failures in the summary |
| `--no-filter`: thousands of TX failures, then `SEQ_GAP` | Did the stats show the whole file sent in a moment? | Fixed: packets that filled by bytes ignored `--max-pps` and burst out (`send_next_packet` now waits for the next slot). If it comes back, check that fix and its test in `test-host` |
| Fault `OVERRUN` | ITCH arrived during the hashmap reset sweep or too fast | Keep the 50 ms after RESET (do not use `--no-reset` mid-run). Packing cannot cause it (itch-replay caps a packet at 12 kept messages and `msg_fifo` absorbs tracker stalls); if it happens anyway, try `--max-msgs 1` and record it here |
| Packed replay on the virtual FPGA: few orders, or `FC_CROSSED` mid-day | The virtual FPGA (~10,000 messages/s) fell behind the host, whose exchange then answers against a later market | `--max-pps 1000` with packing (`scripts/demo-virtual.sh` default), or `--max-msgs 1 --max-pps 10000` |
| Fault `ACK_TIMEOUT` / `CLAIM_TIMEOUT` | Host answered later than 640 µs | Host too slow or exchange off (`--no-exchange`); keep one core free, use `--speed` lower |
| Fault `HASH_FULL` | Too many live orders | Only replay one ticker's filtered file |
| Faults `CROSSED` / `EMPTY_SIDE` / `NEGATIVE` | Book inconsistent with the stream | Wrong ticker (locate) or a file not filtered from the start of day |
| 0 orders, no fault | Trading enabled? (LED G / dashboard pill) Opening cross seen? | `--trade`, `--open-at` for BX files; strategy params (step 5) |
| Dashboard "itch-replay: not connected" | Socket path | Both sides must use the same `--ctl` path |
| Virtual demo: `cannot create TAP interfaces` | `unshare -rn true` | Allow unprivileged user namespaces, or install `dpdk-run` (step 1) |
| Host NIC counts bad/runt frames on port 1 | `ethtool -S` on the port; ILA on `u_sfp2_tx_cdc` (`underruns`) | SFP 2's cut-through FIFO ran dry mid-frame: raise `START_WORDS` in `sfp2_tx_cdc` and rebuild |
| Verilator errors about unknown lint codes | `verilator --version` | Must be 5.054 from `~/.local/bin`, first on `PATH` |

When you fix something new, add it here (symptom, check, fix) and to
`Installation/PITFALLS.md` if it is about the machine setup.
