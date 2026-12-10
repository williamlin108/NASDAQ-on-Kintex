#!/bin/bash
# Build the virtual FPGA (fpga/main.sv in Verilator, SFP ports bridged to TAP interfaces).
# Usage: fpga/sim/vfpga/build.sh        -> fpga/sim/vfpga/build/vfpga
# Needs Verilator 5.x with --timing (Installation/install.sh installs it) and a C++20 compiler.
set -euo pipefail

# Prefer the Verilator 5.054 that Installation/tools/build-verilator.sh puts in ~/.local/bin
if [ -x "$HOME/.local/bin/verilator" ]; then PATH="$HOME/.local/bin:$PATH"; fi

# Print an error and exit.
die() {
	echo "build.sh: $*" >&2
	exit 1
}

# Build the simulator from the RTL, the debug-IP stubs and the Ethernet model.
main() {
	local here fpga out
	here="$(cd "$(dirname "$0")" && pwd)"
	fpga="$(cd "$here/../.." && pwd)"
	out="$here/build"
	command -v verilator >/dev/null || die "verilator not found (run Installation/install.sh)"
	cd "$fpga"
	# tracker_pkg first; every other RTL file; the stubs except the Ethernet IP, which the
	# vfpga model replaces.
	local -a srcs=(rtl/tracker_pkg.sv)
	local f
	for f in rtl/*.sv; do
		[[ "$f" == rtl/tracker_pkg.sv ]] || srcs+=("$f")
	done
	srcs+=(tb/stubs/IBUFDS.sv tb/stubs/vio_0.sv tb/stubs/ila_0.sv tb/stubs/xpm_fifo_async.sv)
	srcs+=(sim/vfpga/xxv_ethernet_vfpga.sv)
	# Strategy timing from tb_tracker_system's QQQ replay (BX trades QQQ only every few
	# seconds); override with VFPGA_PARAMS, e.g. VFPGA_PARAMS="-GINTERVAL_SHIFT=20 -GFILL_K=4".
	local -a params
	read -r -a params <<<"${VFPGA_PARAMS:--GINTERVAL_SHIFT=34 -GFILL_K=2}"
	verilator --cc --exe --build --timing -O3 -j "$(nproc)" "${params[@]}" \
		-Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD \
		--top-module main --Mdir "$out/obj" -o ../vfpga \
		-CFLAGS "-O2 -std=c++20" \
		"${srcs[@]}" sim/vfpga/vfpga.cpp >"$out.log" 2>&1 \
		|| { tail -30 "$out.log"; die "verilator failed (full log: $out.log)"; }
	echo "built $out/vfpga"
}

mkdir -p "$(dirname "$0")/build"
main "$@"
