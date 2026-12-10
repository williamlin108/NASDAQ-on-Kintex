#!/usr/bin/env bash
# run_all_tests.sh: lint every RTL module and the full hierarchy, then build and
# run every testbench (tb/tb_*.sv) with Verilator and print a summary.
#
# Usage: scripts/run_all_tests.sh            (from anywhere; works in fpga/)
#        CXX=/path/to/clang++ scripts/run_all_tests.sh
#        SIM_ARGS="+skip_real" scripts/run_all_tests.sh   (extra plusargs for every tb)
#
# Lint: each module in rtl/ is linted as the top (-Wall, must give 0 warnings; tracker_pkg
# is listed once, first), then the full hierarchy with main + tb/stubs. Testbenches: each
# tb/tb_X.sv is built with all RTL (main excluded) plus the tb helpers (tb_replay,
# tb_ouch_model), must build with 0 warnings and print "PASS tb_X: N checks".
# Exit status: 0 when everything passes, 1 otherwise.

set -euo pipefail

# Prefer the Verilator 5.054 that Installation/tools/build-verilator.sh puts in ~/.local/bin
if [ -x "$HOME/.local/bin/verilator" ]; then PATH="$HOME/.local/bin:$PATH"; fi

cd "$(dirname "${BASH_SOURCE[0]}")/.."

CXX="${CXX:-/opt/homebrew/opt/llvm/bin/clang++}"
SIM_ARGS="${SIM_ARGS:-}"
WORK="$(mktemp -d /tmp/trk_run_all.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

# RTL file lists: tracker_pkg first, then every other module; main needs the IP stubs.
RTL=(rtl/tracker_pkg.sv)
for f in rtl/*.sv; do
  [[ "$f" == rtl/tracker_pkg.sv ]] || RTL+=("$f")
done
CORE=()
for f in "${RTL[@]}"; do
  [[ "$f" == rtl/main.sv ]] || CORE+=("$f")
done
STUBS=(tb/stubs/*.sv)
HELPERS=(tb/tb_replay.sv tb/tb_ouch_model.sv)

declare -a RESULTS=()
FAILS=0

# Records one result line and counts failures.
record() {
  local status="$1" name="$2" detail="$3"
  RESULTS+=("$(printf '%-5s %-28s %s' "$status" "$name" "$detail")")
  if [[ "$status" != PASS ]]; then
    FAILS=$((FAILS + 1))
  fi
}

# Lints one top module with -Wall; any warning fails.
lint_top() {
  local top="$1"
  shift
  local log="$WORK/lint_$top.log"
  if verilator --lint-only -Wall "$@" --top-module "$top" >"$log" 2>&1; then
    record PASS "lint $top" "0 warnings"
  else
    record FAIL "lint $top" "$(grep -c '^%' "$log" || true) messages (see below)"
    sed -n '1,40p' "$log"
  fi
}

echo "== Lint =="
for f in "${RTL[@]}"; do
  m="$(basename "$f" .sv)"
  [[ "$m" == tracker_pkg ]] && continue
  # main is the full hierarchy, linted below.
  [[ "$m" == main ]] && continue
  # The IP stubs are listed too: sfp2_tx_cdc instantiates the XPM FIFO.
  lint_top "$m" "${CORE[@]}" "${STUBS[@]}"
done
# Full hierarchy as Vivado sees it: tracker_pkg, every other rtl/*.sv, the IP stubs, top main.
lint_top main "${RTL[@]}" "${STUBS[@]}"

echo "== Testbenches =="
for tbf in tb/tb_*.sv; do
  tb="$(basename "$tbf" .sv)"
  # The replay and the OUCH model are helpers, not testbenches.
  [[ "$tb" == tb_replay || "$tb" == tb_ouch_model ]] && continue
  mdir="$WORK/$tb"
  blog="$WORK/build_$tb.log"
  slog="$WORK/sim_$tb.log"
  extra=()
  [[ "$tb" == tb_tracker_system ]] && extra=("${HELPERS[@]}")
  [[ "$tb" == tb_sfp2_link ]] && extra=(tb/stubs/xpm_fifo_async.sv)
  echo "-- $tb: build"
  if ! verilator --binary -j 0 -Wall -Wno-fatal --MAKEFLAGS "CXX=$CXX" \
      "${CORE[@]}" "${extra[@]}" "$tbf" --top-module "$tb" -Mdir "$mdir" >"$blog" 2>&1; then
    record FAIL "$tb" "build failed"
    grep -E -A3 '^%' "$blog" | sed -n '1,40p' || true
    continue
  fi
  nwarn="$(grep -c '^%Warning' "$blog" || true)"
  echo "-- $tb: run"
  # shellcheck disable=SC2086  # SIM_ARGS is a list of plusargs
  if "$mdir/V$tb" $SIM_ARGS >"$slog" 2>&1; then :; fi
  pass_line="$(grep -E "^PASS $tb: [0-9]+ checks" "$slog" || true)"
  if [[ -n "$pass_line" && "$nwarn" == 0 ]]; then
    record PASS "$tb" "$pass_line"
  elif [[ -n "$pass_line" ]]; then
    record FAIL "$tb" "$pass_line, but $nwarn build warnings"
    grep -E -A3 '^%Warning' "$blog" | sed -n '1,40p' || true
  else
    record FAIL "$tb" "$(grep -E "^FAIL|Fatal|Error" "$slog" | head -n 1 || true)"
    tail -n 30 "$slog"
  fi
  # Keep the tracker system's statistics in the output.
  if [[ "$tb" == tb_tracker_system ]]; then
    grep -E '^(part|\[)' "$slog" | grep -v '^\[progress\]' || true
  fi
  rm -rf "$mdir"
done

if command -v shellcheck >/dev/null 2>&1; then
  # Path relative to fpga/ (we cd'd there above), so it works from any start dir.
  if shellcheck scripts/run_all_tests.sh; then
    record PASS "shellcheck" "clean"
  else
    record FAIL "shellcheck" "warnings"
  fi
fi

echo
echo "== Summary =="
printf '%s\n' "${RESULTS[@]}"
if [[ "$FAILS" -eq 0 ]]; then
  echo "ALL PASS (${#RESULTS[@]} items)"
  exit 0
fi
echo "FAILED: $FAILS of ${#RESULTS[@]} items"
exit 1
