# Trader (Vivado project)

FPGA side of the trader, for the Alibaba Cloud FPGA board (Kintex UltraScale+
`xcku3p-ffvb676-2-e`). Created in Vivado 2026.1.

## Open it

Open `Trader.xpr` in Vivado (File → Project → Open). Generated folders
(`Trader.cache`, `.runs`, `.sim`, …) are git-ignored and are recreated on open.

## Files

| File | State (2026-12-09) |
|---|---|
| `Trader.srcs/sources_1/new/main.sv` | Empty stub (top level, no ports yet) |
| `Trader.srcs/sources_1/new/memoryHandler.v` | Empty stub |
| `Trader.srcs/sources_1/new/volumeDerivativeTracker.sv` | Empty stub |
| `Trader.srcs/constrs_1/imports/Xlinx/alibaba_cloud_fpga.xdc` | Board pinout; **needs work** (below) |

## XDC: open work

- The pinout is partly reverse-engineered and unverified; cross-check it against
  Corundum's board XDC for this card.
- Port names in the XDC must match `main`'s ports, which don't exist yet. Until they
  do, Vivado will warn that the constraints match no ports.
- LEDs are `LVCMOS33` on purpose: banks 86/87 also carry 3.3 V signals (see the
  comment at the top of the XDC).
- Not yet synthesized or implemented; no DRC or timing results.
