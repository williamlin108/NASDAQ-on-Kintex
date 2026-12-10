# Trader (Vivado project)

NASDAQ TotalView-ITCH 5.0 / OUCH 4.2 0+ spread-capture HFT engine for the Alibaba Cloud
AS02MC04 FPGA card (AMD Kintex UltraScale+ `xcku3p-ffvb676-1-e`), targeting Vivado 2026.1.

## Open & build in Vivado 2026.1

1. Open `Trader.xpr` in Vivado (File → Project → Open). Generated folders (`Trader.cache`,
   `.runs`, `.sim`, `.gen`, `.ip_user_files`) are git-ignored and recreated on open.
2. **Standalone synthesis (no IP generation required):** run **Run Synthesis** directly.
   `main.sv` synthesizes the full 65,536-order UltraRAM book (`HASH_IDX_W = 14`) and HFT
   pipeline on the 100 MHz LVDS clock (`clk_100mhz`), gated by an idle-safe BIST LFSR on
   `!IIC_SDA_SFP_1` so Vivado preserves all URAM/BRAM/FSM paths with zero unmatched-port
   warnings.
3. **Full Dual-10GBASE-R SFP28 build (156.25 MHz, zero paid MAC license):** in the Vivado
   Tcl Console, run:
   ```tcl
   source scripts/create_eth_ip.tcl
   ```
   This creates `xxv_ethernet_0` in license-free `Ethernet PCS/PMA 64-bit` (`BASE-R`
   XGMII) mode on Quad 227 (`Quad_X0Y3`: SFP 1 = `GTYE4_CHANNEL_X0Y15` inbound ITCH,
   SFP 2 = `GTYE4_CHANNEL_X0Y14` bidirectional OUCH) and sets `USE_XXV_ETH_IP=1` on
   `sources_1` so `main.sv` binds the serial transceivers and dual `eth_xgmii_axis_mac`
   cores automatically. Then run Synthesis → Implementation → Generate Bitstream.

## Files

| File | State (2026-12-09) |
|---|---|
| `Trader.srcs/sources_1/new/hft_pkg.sv` | Shared AXI-Stream / ITCH / OUCH types, structs, and `div100_exact` tick helpers |
| `Trader.srcs/sources_1/new/moldudp_itch_parser.sv` | Cut-through 64-bit Ethernet/IPv4/UDP/MoldUDP64 + multi-message ITCH 5.0 parser |
| `Trader.srcs/sources_1/new/memoryHandler.sv` | 4-way d-left UltraRAM order hash table (`HASH_IDX_W = 14` → 65,536 orders) + victim CAM |
| `Trader.srcs/sources_1/new/spread_tracker.sv` | Pipelined L3 order book, 1-cycle 1024-tick BBO priority encoders, and queue-position tracker |
| `Trader.srcs/sources_1/new/volumeDerivativeTracker.sv` | 16-micro-bucket ITCH-timestamp ring buffer and signed order-flow derivative tracker |
| `Trader.srcs/sources_1/new/decision_matrix.sv` | Symmetric 0+ spread-capture FSM with atomic `OUCH_CMD_REPLACE_IOC` 0-tick scratch |
| `Trader.srcs/sources_1/new/ouch_io.sv` | Point-to-point ARP + IPv4/TCP + SoupBinTCP + pre-warmed OUCH 4.2 TX/RX engine |
| `Trader.srcs/sources_1/new/eth_xgmii_axis_mac.sv` | 10GbE 64-bit XGMII ↔ AXI-Stream MAC (Lane-0/Lane-4 RX align, 60B TX pad, IEEE 802.3 CRC-32) |
| `Trader.srcs/sources_1/new/hft_engine_top.sv` | Pure AXI-Stream HFT core wrapper (`moldudp_itch_parser` → `ouch_io`) |
| `Trader.srcs/sources_1/new/main.sv` | AS02MC04 board top level (`IBUFDS`, Dual 10GBASE-R / standalone BIST mux, LED telemetry) |
| `Trader.srcs/constrs_1/imports/Xlinx/alibaba_cloud_fpga.xdc` | Verified AS02MC04 pinout, `LVCMOS33` Bank 86/87 constraints, Quad 227 GTY & QSPI x4 config (mirrored at `fpga/Trader/alibaba_cloud_fpga.xdc`) |
| `scripts/create_eth_ip.tcl` | Vivado 2026.1 Tcl script generating Dual 10GBASE-R `xxv_ethernet_0` (64-bit XGMII PCS/PMA) |
| `Trader.srcs/sim_1/new/tb_*.sv` | Unit and full-system (`tb_hft_system.sv`) self-checking SystemVerilog testbenches |
| `architecture-diagram.png` | Original high-level RTL block diagram (ITCH parser, Spread/Volume trackers, Decision Matrix, OUCH I/O) |

## XDC & verification status (2026-12-09)

- **XDC pinout verified against Corundum AS02MC04:** `diff_100mhz_clk_p/n` (`E18`/`D18`,
  `LVDS`, `DIFF_TERM_ADV TERM_100`), Quad 227 `sfp_mgt_clk_p/n` (`K7`/`K6`, 156.25 MHz),
  SFP 1 (`GTYE4_CHANNEL_X0Y15`), SFP 2 (`GTYE4_CHANNEL_X0Y14`), `pcie_perstn_rst` (`A9`),
  and 3.3 V `LVCMOS33` LEDs/sideband in HD Banks 86/87. SFP `TX_DISABLE` and `RS0/RS1`
  are hardwired enabled on the AS02MC04 PCB and omitted from FPGA ports.
- **Board LED map:** `GPIO_LED_H` = heartbeat, `GPIO_LED_G` = engine ready, `GPIO_LED_R` =
  halt/gap/stop-loss/fault, `GPIO_LED_1` = ITCH RX active, `GPIO_LED_2` = TCP/FSM active,
  `GPIO_LED_3` = +1 tick win, `GPIO_LED_4` = 0-tick scratch, `SFP_1_LED` / `SFP_2_LED` =
  cage link OK.
- **Verified in simulation (2026-12-09):** Verilator `-Wall` lint and RTL testbenches
  (`tb_eth_xgmii_axis_mac`, unit testbenches, and `tb_hft_system`).
- **Verified in Vivado 2026.1 batch mode (2026-12-09, on a project copy):** `create_eth_ip.tcl`
  generates `xxv_ethernet_0` as BASE-R with Core 0 on `X0Y15` and Core 1 on `X0Y14`; the IP's
  out-of-context synthesis completes; `main` elaborates in both standalone and `USE_XXV_ETH_IP`
  modes; the `u_xxv_eth` port map matches the 2026.1 `.veo` exactly. `generate_target` prints
  `IP_Flow 19-651` "unlicensed" critical warnings for `xxv_eth_mac_pcs`/`basekr`/`tsn` even in
  PCS/PMA-only mode; whether `write_bitstream` accepts the IP is not yet tested.
- **I/O voltage audit (2026-12-09):** every pin matches the Taxi `cndm` AS02MC04 XDC
  (fpganinja/taxi). Vivado I/O-planning DRC on the XDC: zero `BIVC-1` (a negative control with
  one Bank 86 pin set to LVCMOS18 does raise `BIVC-1`). 3.3 V pins are all LVCMOS33 in HD Banks
  86/87; the LVDS 100 MHz clock is in HP Bank 67.
- **Speed grade (2026-12-09):** project targets `-1-e`, as Taxi does; the chip marking (`1E` or
  `2E`) is not checked. Timing closed at -1 also holds on a -2 chip.
- **Not yet tested (2026-12-09):** Vivado 2026.1 synthesis/implementation timing reports
  and live hardware bring-up on the AS02MC04 card.

## Run Verilator simulation

From the repo root:

```sh
# 10G XGMII <-> AXI-Stream MAC loopback & CRC-32 verification
verilator --binary -j 0 -Wall --MAKEFLAGS CXX=/opt/homebrew/opt/llvm/bin/clang++ \
  fpga/Trader/Trader.srcs/sources_1/new/eth_xgmii_axis_mac.sv \
  fpga/Trader/Trader.srcs/sim_1/new/tb_eth_xgmii_axis_mac.sv \
  --top-module tb_eth_xgmii_axis_mac -Mdir /tmp/obj_mac && /tmp/obj_mac/Vtb_eth_xgmii_axis_mac

# End-to-end ITCH -> Book -> Flow -> Decision -> OUCH system simulation
verilator --binary -j 0 -Wall --MAKEFLAGS CXX=/opt/homebrew/opt/llvm/bin/clang++ \
  fpga/Trader/Trader.srcs/sources_1/new/hft_pkg.sv \
  fpga/Trader/Trader.srcs/sources_1/new/moldudp_itch_parser.sv \
  fpga/Trader/Trader.srcs/sources_1/new/memoryHandler.sv \
  fpga/Trader/Trader.srcs/sources_1/new/spread_tracker.sv \
  fpga/Trader/Trader.srcs/sources_1/new/volumeDerivativeTracker.sv \
  fpga/Trader/Trader.srcs/sources_1/new/decision_matrix.sv \
  fpga/Trader/Trader.srcs/sources_1/new/ouch_io.sv \
  fpga/Trader/Trader.srcs/sources_1/new/hft_engine_top.sv \
  fpga/Trader/Trader.srcs/sim_1/new/tb_hft_system.sv \
  --top-module tb_hft_system -Mdir /tmp/obj_sys && /tmp/obj_sys/Vtb_hft_system
```
