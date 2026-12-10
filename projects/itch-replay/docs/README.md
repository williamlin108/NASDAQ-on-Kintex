# itch-replay

The host side of the system. It streams a NASDAQ TotalView-ITCH 5.0 file to the FPGA as
MoldUDP64 (DPDK port 0, cabled to FPGA SFP 1), runs the simulated exchange that answers the
FPGA's OUCH 5.0 orders (DPDK port 1, cabled to SFP 2), reads the FPGA's telemetry, and
reports everything to the dashboard. Wire formats: [docs/protocol.md](../../../docs/protocol.md).

How to build, run and debug DPDK programs here: [user guide](../../../docs/user-guide.md).
How the setup works: [how-it-works.md](../../../docs/how-it-works.md).
Bringing up the whole system: [BRINGUP.md](../../../docs/BRINGUP.md).

## Files

| File | What it does |
|---|---|
| [src/main.c](../src/main.c) | Command line, then the replay or the dashboard service |
| [src/dpdk_io.c](../src/dpdk_io.c) | DPDK ports, frame I/O and TSC clock for the engine; the two run modes |
| [src/replay.c](../src/replay.c) | The engine (no DPDK): pacing, MoldUDP64, injections, OUCH answers, telemetry, JSON events, commands |
| [src/exchange.c](../src/exchange.c) | Simulated exchange for the FPGA's orders: same rules as `fpga/tb/tb_ouch_model.sv` |
| [src/itch_file.c](../src/itch_file.c) | Loads `.gz` or plain ITCH files, filtered to one ticker (or the whole market) and from a start time |
| [src/wire.c](../src/wire.c) | Ethernet/IPv4/UDP, MoldUDP64, ITCH builders, OUCH 5.0, telemetry, control |
| [src/ctl.c](../src/ctl.c) | Unix-socket JSON-lines server for the dashboard |
| [src/jsonl.c](../src/jsonl.c) | Minimal JSON helpers for the commands |
| [tools/itch_filter.c](../tools/itch_filter.c) | `itch-filter`: cuts one stock out of a raw NASDAQ day file (no DPDK) |
| [tests/test_host.c](../tests/test_host.c) | Unit tests: wire formats at the FPGA's byte offsets, filtering, every exchange rule, the engine with a fake NIC |
| `eal.conf` / `eal-virtual.conf` | DPDK arguments for the real NIC / for the virtual FPGA |

Everything except `main.c`, `dpdk_io.c` and `ctl.c` is plain C17, so `itch-filter` and the
tests build even where DPDK is not installed.

## Build and test

```sh
meson setup build        # once
ninja -C build           # itch-replay, itch-filter, test-host; zero warnings expected
meson test -C build      # or ./build/test-host
```

## Running

```sh
./run                                                    # print the ports and exit
./run -- --file ../../fpga/tb/data/20191230_QQQ.itch --open-at 11:30 --trade
./run -- --file ~/itch/12302019.NASDAQ_ITCH50.gz --ticker QQQ --save-filtered ~/itch/QQQ.itch
./run -- --ctl /tmp/itch-replay.sock                     # service mode for the dashboard
```

The command-line mode loads the file, sends HELLO and RESET to the FPGA, waits 50 ms,
streams the file, keeps answering for `--tail-ms` and prints a summary. `./run -- --help`
lists all options; the important ones:

| Option | Default | Meaning |
|---|---|---|
| `--file PATH` | | Raw NASDAQ `*.NASDAQ_ITCH50.gz` or a filtered plain file |
| `--ticker SYM` | `QQQ` | Stock to replay; must match the bitstream's `SYMBOL` |
| `--speed X` | `1` | 1 = real time, 0 = as fast as possible |
| `--max-pps N` | none | Packet rate cap (use 10000 with the virtual FPGA) |
| `--open-at HH:MM` | off | Inject an opening cross; needed for BX files like the bundled one |
| `--start-at HH:MM` | off | Start mid-day: skip records before then except S and R; opens trading 5 min later unless `--open-at` (see `docs/protocol.md`, "Starting mid-day") |
| `--no-filter` | off | Send every stock, not only `--ticker`; the FPGA's pre-filter drops the rest. The ticker's R must be in the file |
| `--trade` | off | Send TRADE on after starting |
| `--ctl PATH` | | Service mode: the dashboard drives it over this socket |
| `--save-filtered PATH` | | Also write the filtered records (load them next time in a moment) |
| `--max-msgs N` | `64` | Most ITCH messages per packet. A packet carries the records already due when it leaves: one when the feed is quiet, many in a burst, as on the real feed (and always full at `--speed 0`). `1` sends one per packet. Whatever N is, a packet never holds more than 12 messages the FPGA keeps (S, R, our stock's; `REPLAY_FPGA_KEEP_MAX`), the most it takes without overrunning; other stocks' messages are dropped by the FPGA first and do not count |
| `--drain-us N` | `20` | Gap between an injected message and its OUCH answer |
| `--port-itch N` / `--port-ouch N` | `0` / `1` | Which DPDK port is cabled to SFP 1 / SFP 2 |
| `--host-ip`, `--fpga-ip`, `--fpga-mac` | `192.168.10.1`, `.2`, `02:00:00:4b:55:33` | Addresses |
| `--no-exchange`, `--no-reset`, `--events` | | Do not answer orders / do not reset the FPGA / print every event |

### Raw NASDAQ files

NASDAQ publishes sample days as `MMDDYYYY.NASDAQ_ITCH50.gz` (several GB, whole market). They
load directly; the loader streams the gzip and keeps only the `S` messages and the ticker's
messages (found through its `R` stock directory record). A full day takes a few minutes to
filter, so filter once and keep the result:

```sh
./build/itch-filter ~/itch/12302019.NASDAQ_ITCH50.gz --ticker QQQ --out ~/itch/QQQ_20191230.itch
```

`itch-filter` prints JSON progress lines (the dashboard's import uses it).

**Whole market (`--no-filter`).** To feed the FPGA the unfiltered market, as the real feed
would, load the raw day file with `--no-filter`: every message goes out, packed up to
`--max-msgs` per packet (64 fits about 1,400 bytes), and the FPGA's pre-filter drops the other
stocks. Everything loaded is held in memory, which for a full whole-market day is the
file's uncompressed size (several times the `.gz`): use `--start-at` to load only part of
the day. The virtual FPGA simulates every clock cycle and is far slower than the board, so
replay a window there rather than a whole day. The ticker's `R` message must be in the
file, even with `--start-at` (the loader keeps every `R`).

## Status (2026-12-10)

- Builds with zero warnings against DPDK 25.11.3 (WSL Ubuntu 26.04); `test-host` passes 139 checks.
- `--no-filter` on the virtual FPGA, with generated whole-market data (the QQQ day plus 9
  made-up messages for 200 other stocks after each record; 4.5 million records, not in the
  repo): 112,405 packets filled to ~1,400 bytes, 0 TX failures, no fault, 3,326 orders,
  911 fills, ending LONG 100. The first try sent the whole file in one burst: a packet that
  filled by bytes started the next one at once instead of waiting for `--max-pps`, the TAP
  queue dropped 64,774 packets and the FPGA stopped on `FC_SEQ_GAP`. Fixed in
  `send_next_packet`, with a test. Not yet run on a real NASDAQ whole-market file.
- `--start-at 12:00` on the virtual FPGA (QQQ day, packed, `--max-pps 1000`): the open is
  injected at 12:05, no fault, ~2,270 orders, ~545 fills, LONG 100. The afternoon packs
  more than the virtual FPGA's ~10,000 messages/s, so it ends behind the host: give
  `--tail-ms 40000`, or the run stops while it is still catching up.
- **End to end with the virtual FPGA** (`fpga/sim/vfpga`, through `net_af_packet`): the
  whole bundled QQQ day, packed (the default, 12 per packet) with `--speed 0 --max-pps 1000
  --open-at 11:30 --trade`, ran with no fault: 3111 orders, 773 fills, 2338 cancels, ending
  LONG 100 like the FPGA's own system testbench. With `--max-msgs 1 --max-pps 10000`: 2788
  orders, 947 fills, no fault. The virtual FPGA handles about 10,000 messages/s; faster and
  it falls behind the host's exchange (see `docs/protocol.md`).
- **Not yet run on the ConnectX-4 Lx and the board.** See [BRINGUP.md](../../../docs/BRINGUP.md).
- The latency printed ("last ITCH packet -> OUCH") is measured from the last ITCH packet
  sent, not from the message that triggered the order; with the virtual FPGA it is
  simulation time and means nothing.
