# Agent instructions: NASDAQ on Kintex

An FPGA (AS02MC04, XCKU3P) tracks one NASDAQ stock from ITCH and trades it over OUCH; a DPDK
host (ConnectX-4 Lx) replays recorded ITCH to it, plays the exchange, and a web dashboard
shows everything. Start with [README.md](README.md).

**Setting up or testing on the real machine? Follow [docs/BRINGUP.md](docs/BRINGUP.md) step by step.**

## Map

| Path | What | Tests |
|---|---|---|
| `fpga/` | SystemVerilog design, Vivado scripts, bitstream | `bash fpga/scripts/run_all_tests.sh` (Verilator 5.054) |
| `fpga/sim/vfpga/` | Virtual FPGA: the RTL in Verilator, bridged to two TAP interfaces | `scripts/demo-virtual.sh --cli` |
| `projects/itch-replay/` | DPDK host: ITCH replay, OUCH exchange, control socket | `meson test -C projects/itch-replay/build` |
| `projects/dashboard/` | Web GUI (Python stdlib + plain JS), talks to itch-replay | `python3 -I projects/dashboard/server.py --demo projects/dashboard/demo/qqq-virtual-20191230.jsonl.gz` |
| `Installation/` | Machine setup (DPDK, mlx5, hugepages, Verilator) | `Installation/verify.sh --full`; read `Installation/AGENTS.md` first |
| `docs/protocol.md` | Every byte on the wire and the dashboard API | |
| `master-prompt/` | Original FPGA design handoff and protocol specs | |

## Replaying data (itch-replay)

Run from `projects/itch-replay` with `./run -- [options]`; the full list is `--help` and
[projects/itch-replay/docs/README.md](projects/itch-replay/docs/README.md).

- `--file F --ticker SYM`: `SYM` must be the bitstream's `SYMBOL` (QQQ). The file is a raw
  NASDAQ `.gz` day or a filtered plain file; it must contain SYM's `R` (stock directory).
- `--no-filter`: send the whole market; the FPGA's pre-filter drops the other stocks. A
  whole day is held in RAM uncompressed, so combine it with `--start-at`.
- `--start-at HH:MM`: start mid-day. Everything before is skipped except `S` and `R`. The
  FPGA needs no change: the book starts empty and fills as orders arrive; cancels of unseen
  orders are ignored. Trading opens 5 minutes later unless `--open-at` is given.
- `--open-at HH:MM`: inject an opening cross; BX files (the bundled QQQ file) have none, and
  the FPGA never trades without one.
- Packets carry the messages already due when they leave (one when quiet, many in a burst),
  up to `--max-msgs N` (default 64; `1` = one per packet) but never more than 12 the FPGA
  keeps (S, R, ours): more can overrun it (`FC_OVERRUN`, trading stops until RESET). The
  FPGA's input FIFO (`msg_fifo`) absorbs tracker stalls; the 12 comes from the parser.
- `--speed 0` is as fast as possible. The virtual FPGA handles about 10,000 messages/s:
  `--max-pps 1000` with the default packing (`scripts/demo-virtual.sh` does this), or
  `--max-pps 10000` with `--max-msgs 1`. Faster and it falls behind the host's exchange.
  Busy stretches (the afternoon after `--start-at`, `--no-filter`) still leave it behind at
  the end: give `--tail-ms 40000` so the run does not stop while it catches up.

## Rules

- Code style: [docs/coding-standards.md](docs/coding-standards.md) (one-sentence summary per
  function, shellcheck-clean scripts, C with zero warnings, Python stdlib only run with `python3 -I`).
- DPDK programs run through `./run` / `~/.local/bin/dpdk-run`, never `sudo`.
- A change to the wire format changes `docs/protocol.md`, the RTL (`fpga/rtl/sfp2_*.sv`), the
  host (`projects/itch-replay/src/wire.c`) and their tests together.
- After any RTL change: run the FPGA tests, rebuild in Vivado, check timing, and replace
  `fpga/vivado/bitstream/main.bit` + `main.ltx` in the same commit.
- Record new problems with their fix in the debugging table of `docs/BRINGUP.md`.
