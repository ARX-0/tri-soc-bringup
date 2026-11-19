#!/usr/bin/env bash
# bringup.sh - one entry point for the Tri-SoC FPGA emulation flow and the simulation flow.
#   ./bringup.sh                run the menu (1 = FPGA, 2 = SIM)
#   ./bringup.sh --reconfigure  ask every path again
#   ./bringup.sh --check        only run the path check for the chosen mode
# Paths live in bringup.conf (asked once). To move to another PC: copy this folder, run it, answer the path questions.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

RECONF=0; CHECK_ONLY=0
case "${1:-}" in
	--reconfigure) RECONF=1 ;;
	--check)       CHECK_ONLY=1 ;;
	-h|--help)     sed -n '2,6p' "$0"; exit 0 ;;
	"")            ;;
	*)             die "unknown option $1 (see --help)" ;;
esac
export RECONF CHECK_ONLY

load_conf

echo
echo "  Tri-SoC bring-up"
echo "    1) FPGA debug session  (OpenOCD, GDB I-Class :3333 / C-Class :3334, two gtkterm windows)"
echo "    2) FPGA sanity tests   (same, without gtkterm; test menu, Exit closes everything)"
echo "    3) SIM (simulation)"
read -r -p "  choose [1/2/3]: " choice

case "$choice" in
	1)
		# the FPGA tools live on the FPGA PC, so they are searched inside fpga.sh after the IP and password are entered
		exec bash "$HERE/fpga.sh" $([ "$CHECK_ONLY" = 1 ] && echo --check)
		;;
	2)
		exec bash "$HERE/fpga.sh" $([ "$CHECK_ONLY" = 1 ] && echo --check || echo --sanity)
		;;
	3)
		resolve_paths sim
		check_group sim 1 || exit 1
		[ "$CHECK_ONLY" = 1 ] && exit 0
		exec bash "$HERE/sim.sh"
		;;
	*) die "no valid choice" ;;
esac
