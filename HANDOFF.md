# Agent Handoff — NASDAQ-on-Kintex (2026-12-09)

> **Purpose:** Complete context and next steps for an agent picking up Vivado 2026.1
> synthesis, implementation, bitstream generation, and hardware bring-up on the Windows
> Vivado machine (and closed-loop testing with the Ubuntu DPDK host).
> Follow `AGENTS.md` and `docs/coding-standards.md` before changing any code.

## 1. Current State (as of 2026-12-09, `main` @ `fb1c641`)

### Verified locally (macOS Verilator 5.054 + Clang 17 + Python 3)
- **Full 12-module SystemVerilog RTL lint (`main.sv`):** `0 warnings, 0 errors` (`verilator --lint-only -Wall`).
- **All 7 SystemVerilog testbenches pass:**
  - `tb_moldudp_itch_parser.sv` (21 protocol/multi-message checks)
  - `tb_spread_tracker.sv` (52 checks: 4-way URAM hashmap, 1024-tick BBO priority encoder, `Gen Counter` queue tracking, inflight CAM)
  - `tb_volume_tracker.sv` (1,077 cycle-accurate scoreboard checks)
  - `tb_decision_matrix.sv` (7/7 0+ strategy suites: +1 tick win, weak-queue cancel, atomic Replace-IOC scratch, stop-loss, halt)
  - `tb_ouch_io.sv` (5/5 suites: ARP, TCP 3-way handshake, SoupBinTCP, OUCH 4.2 `'O'`/`'X'`/`'U'`/`'A'`/`'E'`/`'C'`/`'J'`, RFC 1071 checksums `== 0xFFFF`)
  - `tb_eth_xgmii_axis_mac.sv` (33 good frames + 2 CRC-32 error checks, Lane-0 & Lane-4 XGMII alignment)
  - `tb_hft_system.sv` (end-to-end closed-loop `hft_engine_top`: +1 tick win, atomic `Replace-IOC` 0-tick scratch, `'H'` halt)
- **1-day real NASDAQ BX ITCH 5.0 co-simulation (Dec 30, 2019, `20191230.BX_ITCH_50.gz`):**
  - Replayed **1,149,715** real messages across AAPL (72,634), SPY (626,579), and QQQ (450,502) through compiled Verilator RTL + `projects/itch-replay/src/itch_proto.c` virtual exchange (`28.88M` RTL cycles): **0 dropped packets**, **0 stuck positions**, **`102.4 ns` median (16 cycles @ 156.25 MHz)** wire-to-wire RTL latency.
- **Host C17 & Python suite (`projects/itch-replay/`):** `clang -std=gnu17 -Wall -Wextra -Werror` builds with 0 warnings; `tests/test_proto.c` and `tools/gen_dummy_itch.py` pass.
- **Vivado 2026.1 elaboration on Windows:** `main` + `u_hft_engine` elaborated cleanly; UltraScale+ Bank 0 critical warnings (`CONFIG_VOLTAGE 1.8`, `CFGBVS GND`) were fixed in commit `fb1c641`.

### Not yet verified (your mission on the Windows Vivado + Ubuntu DPDK machines)
1. Generating the `xxv_ethernet_0` Dual 10GBASE-R IP in Vivado 2026.1 via `fpga/Trader/scripts/create_eth_ip.tcl`.
2. Vivado 2026.1 Synthesis, Implementation, DRC, static timing closure at `156.25 MHz` (`6.4 ns`), and Bitstream generation for `xcku3p-ffvb676-2-e`.
3. Linux DPDK build (`ninja -C build`) and physical 10G SFP+ DAC loopback between ConnectX-4 Lx and the Alibaba Cloud AS02MC04 FPGA board.

---

## 2. Architecture & File Map

### FPGA (`fpga/Trader/`, Part: `xcku3p-ffvb676-2-e`, Vivado 2026.1)
| File | Role |
|---|---|
| `Trader.srcs/sources_1/new/hft_pkg.sv` | Shared structs, AXI-Stream byte-lane helpers (`tdata[8*i +: 8]`), exact `div100_exact` tick math |
| `Trader.srcs/sources_1/new/moldudp_itch_parser.sv` | Cut-through 64-bit Eth/IPv4/UDP/MoldUDP64 + multi-message ITCH 5.0 parser |
| `Trader.srcs/sources_1/new/memoryHandler.sv` | 4-way d-left `(* ram_style = "ultra" *)` URAM order hashmap (`HASH_IDX_W=14` = 65,536 orders) + 16-entry victim CAM |
| `Trader.srcs/sources_1/new/spread_tracker.sv` | Pipelined L3 book, 1-cycle 1024-tick BBO priority encoders, `Gen Counter` queue tracker (`my_shares_before`/`my_shares_after`), inflight CAM |
| `Trader.srcs/sources_1/new/volumeDerivativeTracker.sv` | 16-micro-bucket ITCH-timestamped ring buffer computing signed `dv_buy`, `dv_sell`, `net_flow` |
| `Trader.srcs/sources_1/new/decision_matrix.sv` | Symmetric 8-state 0+ queue-sniping FSM with atomic `OUCH_CMD_REPLACE_IOC` 0-tick scratch |
| `Trader.srcs/sources_1/new/ouch_io.sv` | ARP + point-to-point TCP + SoupBinTCP + pre-warmed OUCH 4.2 TX/RX (`'O'`, `'X'`, `'U'` <-> `'A'`, `'U'`, `'E'`, `'C'`, `'J'`) |
| `Trader.srcs/sources_1/new/eth_xgmii_axis_mac.sv` | Pure-RTL 64-bit 10G XGMII <-> AXI-Stream MAC (Lane-0/4 RX align, 60B TX pad, parallel IEEE 802.3 CRC-32) |
| `Trader.srcs/sources_1/new/hft_engine_top.sv` | Pure AXI-Stream top-level core connecting all 5 HFT modules |
| `Trader.srcs/sources_1/new/main.sv` | Board top level (`IBUFDS`, Dual 10GBASE-R `xxv_ethernet_0` under `` `ifdef USE_XXV_ETH_IP ``, or standalone BIST mode, plus LEDs) |
| `Trader.srcs/constrs_1/imports/Xlinx/alibaba_cloud_fpga.xdc` | Verified AS02MC04 constraints (mirrored at `fpga/Trader/alibaba_cloud_fpga.xdc`) |
| `scripts/create_eth_ip.tcl` | Generates license-free `xxv_ethernet_0` (`Ethernet PCS/PMA 64-bit`, 2 cores on `Quad_X0Y3`) and sets `USE_XXV_ETH_IP=1` |

### Host DPDK (`projects/itch-replay/`)
- `src/itch_proto.h`, `src/itch_proto.c`: Portable C17 ITCH 5.0 parser, MoldUDP64 builder, ARP/TCP/SoupBinTCP/OUCH 4.2 virtual FIFO exchange & PnL tracker.
- `src/dpdk_io.h`, `src/dpdk_io.c`, `src/main.c`: Dual-port `mlx5` streamer + `rte_rdtsc()` latency benchmark (0-arg `./run` preserves port-summary smoke check).
- `tools/gen_dummy_itch.py`: `python3 -I` synthetic ITCH 5.0 benchmark generator.

---

## 3. Immediate Next Steps on the Windows Vivado Machine

1. **Pull latest `main`:**
   ```sh
   git pull origin main
   ```
2. **Generate the license-free Dual 10GBASE-R IP (`xxv_ethernet_0`):**
   Open `fpga/Trader/Trader.xpr` in Vivado 2026.1 and run in the **Tcl Console**:
   ```tcl
   cd [get_property DIRECTORY [current_project]]
   source scripts/create_eth_ip.tcl
   ```
   - **Watch out for Vivado 2026.1 `xxv_ethernet` port differences:** After `create_eth_ip.tcl` runs, check the generated instantiation template (`Trader.gen/sources_1/ip/xxv_ethernet_0/xxv_ethernet_0.veo`) against `u_xxv_eth` in `main.sv` (lines 220–287). If Vivado 2026.1 renamed or added any optional `ctl_*`/`stat_*`/`qpll*` port on `xxv_ethernet_0`, update the port map in `main.sv` to match `.veo`.
   - **Verify GTY lane assignment:** Confirm Core 0 maps to `GTYE4_CHANNEL_X0Y15` (SFP 1: `A4/A3` RX, `B7/B6` TX) and Core 1 maps to `GTYE4_CHANNEL_X0Y14` (SFP 2: `B2/B1` RX, `D7/D6` TX) on `Quad_X0Y3` (Quad 227, refclk `K7/K6` = 156.25 MHz). If Vivado assigns Core 0/1 in reverse channel order inside `Quad_X0Y3`, either swap the `gt_rx*/gt_tx*` port connections in `main.sv` or set `CONFIG.LANE1_GT_LOC` / `CONFIG.LANE2_GT_LOC` in `create_eth_ip.tcl`.
3. **Run Synthesis, Implementation & Timing Closure:**
   - Run `synth_1` -> `impl_1` -> `write_bitstream`.
   - Check `report_timing_summary` for `156.25 MHz` (`6.400 ns` period) WNS >= 0. If the 1024-bit BBO priority encoder in `spread_tracker.sv` or the RFC 1071 checksum tree in `ouch_io.sv` has negative slack, add 1 pipeline register stage there.
   - Check `report_utilization`: verify `memoryHandler.sv` inferred `URAM288` blocks (target ~32 URAMs out of 48 available on XCKU3P).
   - Check `report_drc`: verify zero `BIVC-1` (Banks 86/87 are `LVCMOS33`, Bank 0 is `1.8 V` / `CFGBVS GND`) and zero `UCIO-1` unconstrained ports.
4. **Known RTL Improvement Backlog (from 1-day real-data co-sim):**
   - In `decision_matrix.sv` (`FSM_FLATTEN_STOP`), add a short retry backoff (`CFG_COOLDOWN_CYC`) after `OUCH_EVT_CANCELED` so an empty opposite book does not trigger back-to-back IOC retries every cycle.
   - For live hardware JTAG debugging, add `(* mark_debug = "true" *)` to `itch_tvalid`, `itch_tdata`, `engine_state`, `ouch_tx_tvalid`, and `ouch_tx_tdata` and insert a Vivado ILA core.

---

## 4. Matched Network & Protocol Defaults (FPGA `main.sv` <-> Host `itch-replay`)

| Parameter | FPGA (`main.sv`) | DPDK Host (`itch_proto.c`) |
|---|---|---|
| SFP 1 / Port 0 ITCH UDP dst port | `12345` | `12345` |
| Target Ticker / Default Locate | `"AAPL    "` / `1` (auto-latches on `'R'`) | `"AAPL"` / `0` (auto-latches on `'R'`) |
| Default Base Price (`Price(4)`) | `1_750_000` (`$175.00`, `$10.24` window) | `gen_dummy_itch.py` trades around `$175.50` |
| SFP 2 / Port 1 FPGA MAC & IP:Port | `02:00:00:00:00:02` / `10.0.1.2:4000` | `02:00:00:00:00:02` / `10.0.1.2:4000` |
| SFP 2 / Port 1 Host MAC & IP:Port | `1c:34:da:72:c4:9f` / `10.0.1.1:4001` | reads NIC MAC (`enp133s0f1np1`) / `10.0.1.1:4001` |
| OUCH 14-Byte Order Token | `"T3HFT00000"` + BE32 `token` | `"T3HFT00000"` + BE32 `token` |

### Quick Hardware Loopback Command (Ubuntu DPDK Host)
```sh
cd ~/dpdk-projects/projects/itch-replay
python3 -I tools/gen_dummy_itch.py /tmp/dummy.itch
./run -- --itch-file /tmp/dummy.itch --active-syn --paced
```
