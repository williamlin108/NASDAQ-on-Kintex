# itch-replay

Streams binary NASDAQ TotalView-ITCH 5.0 datasets wrapped in MoldUDP64 out of DPDK
port 0 (to FPGA SFP 1 RX) and runs a closed-loop ARP/IPv4/TCP/SoupBinTCP/OUCH 4.2
virtual FIFO exchange on DPDK port 1 (connected to FPGA SFP 2 TX/RX), tracking
round-trip Win/Scratch/Loss PnL and `rte_rdtsc()` tick-to-trade latency.

How to build, run and debug it: [user guide](../../../docs/user-guide.md).
How the setup works: [how-it-works.md](../../../docs/how-it-works.md).

## Status (2026-12-09)

- **Portable protocol & virtual exchange engine (`src/itch_proto.h`, `src/itch_proto.c`):**
  implemented in pure C17 with zero DPDK header dependencies. Covers ITCH 5.0 parsing
  (`S`, `R`, `H`, `A`, `F`, `E`, `C`, `X`, `D`, `U`, `P`), local order book tracking,
  MoldUDP64 Ethernet/IPv4/UDP packetization (default UDP destination port `12345`,
  up to 1400 B payload), ARP responder, passive/active TCP + SoupBinTCP framing with
  RFC 1071 IPv4/TCP/UDP checksums, OUCH 4.2 (`O` 49 B, `X` 19 B, `U` 47 B -> `A` 66 B,
  `U` 80 B, `E` 40 B, `C` 28 B echoing the 14-byte `"T3HFT00000"` + BE32 token), FIFO
  queue-priority matching, and Win/Scratch/Loss PnL + latency accounting.
- **DPDK I/O & CLI (`src/dpdk_io.h`, `src/dpdk_io.c`, `src/main.c`):** supports 0-arg
  `./run` port probing (preserving `verify.sh` and F5 smoke checks) and `--itch-file`
  benchmark streaming in burst or `--paced` (`--speed`) modes with Port 1 OUCH polling.
- **Dataset generator (`tools/gen_dummy_itch.py`):** `python3 -I` stdlib-only generator
  producing 38 binary `[u16 BE len][ITCH 5.0 msg]` records covering `R` Stock Directory,
  `S` Market Open, `A`/`F`/`U`/`C` book setup, a +1 tick winning 0+ trade, a weak-queue
  cancel, and an adverse-move 0-tick Replace-IOC scratch.
- **Verified (2026-12-09):** `tools/gen_dummy_itch.py` and `tests/test_proto.c` +
  `src/itch_proto.c` compiled under Clang (`-std=gnu17 -Wall -Wextra -Werror -O2`) with
  zero warnings and passed all MoldUDP64, RFC 1071 checksum, ARP/TCP handshake, OUCH
  token/frame layout, and Win/Scratch/Loss PnL assertions.
- **Not yet tested on hardware:** physical 10G SFP+ DAC cable loopback between the
  ConnectX-4 Lx host ports and the Alibaba Cloud XCKU3P FPGA board, and native Linux
  DPDK `ninja -C build` execution with live link up.

## Project-specific options

Pass application flags after `--` (via `./run -- ...` or `eal.conf`):

- `--itch-file <path>` (`--file <path>`): binary length-prefixed ITCH 5.0 dataset.
- `--paced` and `--speed <mult>`: pace MoldUDP64 TX using ITCH 48-bit timestamps.
- `--max-msgs <1..64>`: maximum ITCH messages packed per MoldUDP64 packet (default `1`).
- `--udp-port <port>` / `--ouch-port <port>`: MoldUDP64 UDP port (`12345`) and OUCH TCP port (`4001`).
- `--ticker <SYM>` / `--locate <id>`: target stock symbol (`AAPL`) and optional locate override.
- `--active-syn` / `--drain-ms <ms>`: initiate active ARP + TCP `SYN` on Port 1 and set post-stream drain window (`50` ms).

## Next steps

1. Build on the Linux DPDK host (`ninja -C build && meson test -C build`) and verify
   `./run` with 0 args and with `-- --itch-file /tmp/dummy.itch`.
2. Connect ConnectX-4 Lx Port 0 -> FPGA SFP 1 and Port 1 <-> FPGA SFP 2 with 10G SFP+
   DAC cables and capture hardware `rte_rdtsc()` tick-to-trade latency distributions.
