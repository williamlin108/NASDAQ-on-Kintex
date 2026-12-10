#!/bin/bash
# Run the whole system with no NIC and no board: the virtual FPGA (fpga/sim/vfpga),
# itch-replay on DPDK's net_af_packet, and the web dashboard, on the bundled QQQ day.
#
#   scripts/demo-virtual.sh            # dashboard at http://localhost:8080; press Start there
#   scripts/demo-virtual.sh --cli      # replay the whole day once (about 1 min), print the summary
#   scripts/demo-virtual.sh --port 8090 --file ~/itch/filtered/QQQ_12302019.itch
#
# The TAP interfaces need CAP_NET_ADMIN: the script uses a private network namespace
# (unshare -rn, no root) when the kernel allows it, else ~/.local/bin/dpdk-run's caps.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
REPLAY="$REPO/projects/itch-replay"
VFPGA="$REPO/fpga/sim/vfpga/build/vfpga"
DPDK_RUN="$HOME/.local/bin/dpdk-run"
SOCK="/tmp/itch-replay-virtual.sock"
FILE="$REPO/fpga/tb/data/20191230_QQQ.itch"
PORT=8080
MODE=gui
# vfpga simulates ~0.75 M cycles/s, about 10,000 ITCH messages/s: packets carry up to 12 of
# ours, so cap them at 1,000/s (with --max-msgs 1 use 10000); BX has no opening cross
APP_ARGS=(--ticker QQQ --speed 0 --max-pps 1000 --open-at 11:30)
CHILD=""   # background processes to stop on exit (global: the EXIT trap runs after functions return)

# Print an error and exit.
die() {
	echo "demo-virtual.sh: $*" >&2
	exit 1
}

# Parse the command line.
parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
		--cli) MODE=cli ;;
		--port) PORT="$2"; shift ;;
		--file) FILE="$2"; shift ;;
		--inside) MODE="inside-$2"; shift ;;
		-h|--help) sed -n '2,11p' "$0"; exit 0 ;;
		*) die "unknown option $1" ;;
		esac
		shift
	done
}

# Build itch-replay and the virtual FPGA if they are missing.
build_if_needed() {
	if [ ! -x "$REPLAY/build/itch-replay" ]; then
		[ -f "$REPLAY/build/build.ninja" ] || meson setup "$REPLAY/build" "$REPLAY"
		ninja -C "$REPLAY/build"
	fi
	[ -x "$REPLAY/build/itch-replay" ] || die "itch-replay did not build (is libdpdk installed? run Installation/install.sh)"
	[ -x "$VFPGA" ] || "$REPO/fpga/sim/vfpga/build.sh"
}

# Print the command prefix that gives the stack CAP_NET_ADMIN/NET_RAW ("unshare" or "dpdk-run").
choose_runner() {
	if unshare -rn true 2>/dev/null; then
		echo unshare
	elif [ -x "$DPDK_RUN" ]; then
		echo dpdk-run
	else
		die "cannot create TAP interfaces: unshare -rn is not allowed and $DPDK_RUN is missing (run Installation/install.sh)"
	fi
}

# Stop the background child, if any (EXIT trap).
stop_child() {
	local p
	for p in $CHILD; do
		kill -TERM "$p" 2>/dev/null || true
		wait "$p" 2>/dev/null || true
	done
}

# Inside the namespace (or with caps): start vfpga, wait for its TAPs, run itch-replay.
run_inside() {
	local how="$1" mode="$2" pre=()
	[ "$how" = dpdk-run ] && pre=("$DPDK_RUN")
	[ "$how" = unshare ] && ip link set lo up
	"${pre[@]}" "$VFPGA" --quiet &
	CHILD=$!
	trap stop_child EXIT
	trap 'exit 130' INT TERM
	local i
	for i in $(seq 100); do
		ip link show vfpga1 >/dev/null 2>&1 && break
		sleep 0.1
	done
	ip link show vfpga1 >/dev/null 2>&1 || die "vfpga did not create its TAP interfaces"
	# eal-virtual.conf is split into words on purpose
	local -a eal
	read -r -a eal <<<"$(sed 's/#.*//' "$REPLAY/eal-virtual.conf" | tr '\n' ' ')"
	# itch-replay runs in the background too, so a signal reaches this shell at once (wait
	# returns) and stop_child stops both; itch-replay goes first so it prints its summary
	if [ "$mode" = cli ]; then
		"${pre[@]}" "$REPLAY/build/itch-replay" "${eal[@]}" -- --file "$FILE" "${APP_ARGS[@]}" --trade --tail-ms 3000 &
	else
		"${pre[@]}" "$REPLAY/build/itch-replay" "${eal[@]}" -- --ctl "$SOCK" --file "$FILE" "${APP_ARGS[@]}" &
	fi
	CHILD="$! $CHILD"
	wait "${CHILD%% *}"
}

# Start the stack in the background and the dashboard in front; stop both on Ctrl+C.
run_gui() {
	local how="$1"
	rm -f "$SOCK"
	if [ "$how" = unshare ]; then
		unshare -rn "$0" --inside gui-unshare --file "$FILE" &
	else
		"$0" --inside gui-dpdk-run --file "$FILE" &
	fi
	CHILD=$!
	trap stop_child EXIT
	trap 'exit 130' INT TERM
	echo "Open http://localhost:$PORT , then Start (trading is turned on with 'Trading ON'). Ctrl+C stops everything."
	python3 -I "$REPO/projects/dashboard/server.py" --ctl "$SOCK" --port "$PORT"
}

main() {
	parse_args "$@"
	case "$MODE" in
	inside-cli-unshare) run_inside unshare cli; return ;;
	inside-cli-dpdk-run) run_inside dpdk-run cli; return ;;
	inside-gui-unshare) run_inside unshare gui; return ;;
	inside-gui-dpdk-run) run_inside dpdk-run gui; return ;;
	esac
	build_if_needed
	local how
	how="$(choose_runner)"
	echo "virtual FPGA network: $how"
	if [ "$MODE" = cli ]; then
		if [ "$how" = unshare ]; then unshare -rn "$0" --inside cli-unshare --file "$FILE"
		else "$0" --inside cli-dpdk-run --file "$FILE"; fi
	else
		run_gui "$how"
	fi
}

main "$@"
