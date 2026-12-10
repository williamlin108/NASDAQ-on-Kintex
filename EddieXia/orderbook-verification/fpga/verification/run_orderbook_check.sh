#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -x "$HOME/.local/bin/verilator" ]; then PATH="$HOME/.local/bin:$PATH"; fi
command -v verilator >/dev/null || { echo 'Verilator 5.x is required (not installed).' >&2; exit 1; }
CXX="${CXX:-$(command -v clang++ || command -v g++)}"
LIMIT="${LIMIT:-0}"
OUT="${OUT:-verification/output}"
ITCH="${ITCH:-tb/data/20191230_QQQ.itch}"
mkdir -p "$OUT"
python3 verification/orderbook_reference.py generate --itch "$ITCH" --limit "$LIMIT" --output "$OUT/vectors.txt" | tee "$OUT/reference.json"
# Only the tracker core and its dependencies; SFP2, Ethernet and vendor IP
# are deliberately not part of the isolated order-book test.
rtl=(rtl/tracker_pkg.sv rtl/itch_parser.sv rtl/order_hashmap.sv
     rtl/delay_align.sv rtl/level_book.sv rtl/queue_position.sv
     rtl/volume_tracker.sv rtl/decision.sv rtl/spread_logger.sv rtl/tracker_core.sv)
verilator --binary --timing -j "${JOBS:-2}" -Wall --MAKEFLAGS "CXX=$CXX" \
  --top-module tb_orderbook_reference --Mdir "$OUT/obj_dir" \
  "${rtl[@]}" verification/tb_orderbook_reference.sv
"$OUT/obj_dir/Vtb_orderbook_reference" +vectors="$OUT/vectors.txt" +trace="$OUT/rtl_trace.csv"
python3 verification/orderbook_reference.py compare --itch "$ITCH" --limit "$LIMIT" --trace "$OUT/rtl_trace.csv" | tee "$OUT/comparison.json"
