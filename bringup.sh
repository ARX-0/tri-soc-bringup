#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# bringup.sh - the one entry point for Tri-SoC bring-up: FPGA debug, FPGA sanity tests, simulation.
#
# Usage:
#   ./bringup.sh                      menu: 1 FPGA debug  2 FPGA sanity tests  3 SIM  4 FPGA debug evidence
#   ./bringup.sh --check              only run the tool/path check for the chosen mode
#   ./bringup.sh --reconfigure        search and ask for every tool path again
#   ./bringup.sh --yes                do not ask before the FPGA start-up cleanup stops processes
#   ./bringup.sh --check-tests FILE   validate a sanity tests file offline (no hardware needed)
#   ./bringup.sh sanity               open the sanity menu inside a running FPGA debug session
#   ./bringup.sh stop                 stop the running FPGA session (logs are collected first)
#   ./bringup.sh -h | --help          this text
#
# Machine-specific settings live in local/ (git-ignored): bringup.conf, hosts/, profiles/, *.tests.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"

usage() { sed -n '4,16p' "$0" | sed 's/^# \{0,1\}//'; }

RECONF=0; CHECK_ONLY=0
while [ $# -gt 0 ]; do
	case $1 in
		--reconfigure) RECONF=1 ;;
		--check)       CHECK_ONLY=1 ;;
		--yes|-y)      export BRINGUP_YES=1 ;;
		--check-tests) [ -n "${2:-}" ] || die "--check-tests needs a file"
		               exec bash "$ROOT/lib/sanity/check.sh" "$2" ;;
		sanity)        exec bash "$ROOT/lib/sanity/main.sh" ;;
		stop)          exec bash "$ROOT/lib/fpga.sh" stop ;;
		-h|--help)     usage; exit 0 ;;
		*)             die "unknown option '$1' (see ./bringup.sh --help)" ;;
	esac
	shift
done
export RECONF CHECK_ONLY

load_conf

echo
echo "  Tri-SoC bring-up"
echo "    1) FPGA debug session   OpenOCD + GDB per core (I-Class :$GDB_PORT_I, C-Class :$GDB_PORT_C) + gtkterm per UART"
echo "    2) FPGA sanity tests    same session without gtkterm; runs your tests file and writes a report"
echo "    3) SIM                  simulation: interactive tmux run or headless batch"
echo "    4) FPGA debug evidence  a core will not halt: capture the debug-module state for the RTL designer"
read -r -p "  choose [1-4]: " choice || exit 1

fpga_args=()
[ "$CHECK_ONLY" = 1 ] && fpga_args+=(--check)
case $choice in
	1) exec bash "$ROOT/lib/fpga.sh" "${fpga_args[@]}" ;;     # FPGA tools are searched on the FPGA PC, after login
	2) exec bash "$ROOT/lib/fpga.sh" "${fpga_args[@]}" --sanity ;;
	4) exec bash "$ROOT/lib/fpga.sh" "${fpga_args[@]}" --evidence ;;
	3)
		resolve_paths sim
		check_group sim 1 || exit 1
		[ "$CHECK_ONLY" = 1 ] && exit 0
		exec bash "$ROOT/sim/sim.sh"
		;;
	*) die "no valid choice" ;;
esac
