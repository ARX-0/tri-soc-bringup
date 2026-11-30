#!/usr/bin/env bash
# bringup.sh - one entry point for the Tri-SoC FPGA emulation flow and the simulation flow.
#   ./bringup.sh                run the menu (1 = FPGA debug, 2 = FPGA sanity, 3 = SIM)
#   ./bringup.sh --reconfigure  ask every path again
#   ./bringup.sh --check        only run the path check for the chosen mode
#   ./bringup.sh --menu         show the menu this time even when auto-start is on
#   ./bringup.sh --auto-off     turn auto-start off (the menu is shown again every run)
#   ./bringup.sh --linux        FPGA debug; GDB :3333 loads the I-Class ELF, restores the Linux Image, continues
#   ./bringup.sh --cclass       FPGA debug; GDB :3334 loads the C-Class ELF, continues
#   ./bringup.sh --both         both of the above: I-Class first, then C-Class, then both continue together
# Paths live in bringup.conf (asked once). To move to another PC: copy this folder, run it, answer the path questions.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

RECONF=0; CHECK_ONLY=0; FORCE_MENU=0; AUTO_OFF=0; GDB_RUN=""
case "${1:-}" in
	--reconfigure) RECONF=1 ;;
	--check)       CHECK_ONLY=1 ;;
	--menu)        FORCE_MENU=1 ;;
	--auto-off)    AUTO_OFF=1 ;;
	--linux|--cclass|--both) GDB_RUN=${1#--} ;;
	-h|--help)     sed -n '2,11p' "$0"; exit 0 ;;
	"")            ;;
	*)             die "unknown option $1 (see --help)" ;;
esac
export RECONF CHECK_ONLY

load_conf
if [ "$AUTO_OFF" = 1 ]; then AUTO_START=""; save_conf; say "auto-start is off - the menu is shown every run"; fi

# auto-start (set by answering y at the end of a start-up): no menu, no profile question.
# A key pressed during the countdown (or --menu) shows the menu instead.
choice=""; BRINGUP_AUTO=0
export BRINGUP_GDB_RUN=$GDB_RUN
if [ -n "$GDB_RUN" ]; then                     # a GDB run mode means the FPGA debug session; profile from auto-start if set
	choice=1
	a_prof=${AUTO_START#*:}
	if [ -n "$AUTO_START" ] && [ -f "$HERE/profiles/$a_prof.mc" ]; then BRINGUP_AUTO=1; export BRINGUP_PROFILE=$a_prof; fi
	say "FPGA debug session, GDB run mode: $GDB_RUN"
elif [ -n "$AUTO_START" ] && [ "$FORCE_MENU" = 0 ] && [ "$RECONF" = 0 ] && [ "$CHECK_ONLY" = 0 ] && [ -t 0 ]; then
	a_mode=${AUTO_START%%:*}; a_prof=${AUTO_START#*:}
	if [[ $a_mode =~ ^[12]$ ]] && [ -f "$HERE/profiles/$a_prof.mc" ]; then
		a_name=$([ "$a_mode" = 1 ] && echo "FPGA debug session" || echo "FPGA sanity tests")
		w=${AUTO_WAIT:-2}; [[ $w =~ ^[0-9]+$ ]] || w=2
		k=""
		if [ "$w" -gt 0 ]; then
			printf '\n  Tri-SoC bring-up: %s, profile %s - starting in %s s (any key = menu) ' "$a_name" "$a_prof" "$w"
			read -r -s -n 1 -t "$w" k && k=menu; echo
		fi
		if [ "$k" != menu ]; then choice=$a_mode; BRINGUP_AUTO=1; export BRINGUP_PROFILE=$a_prof; fi
	else
		say "auto-start '$AUTO_START' no longer fits (profile missing?) - showing the menu"
	fi
fi
export BRINGUP_AUTO

[ -z "$choice" ] && {
echo
echo "  Tri-SoC bring-up"
echo "    1) FPGA debug session  (OpenOCD, GDB I-Class :3333 / C-Class :3334, two gtkterm windows)"
echo "    2) FPGA sanity tests   (same, without gtkterm; test menu, Exit closes everything)"
echo "    3) SIM (simulation)"
read -r -p "  choose [1/2/3]: " choice
}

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
