#!/usr/bin/env bash
# bringup.sh - starts the Tri-SoC FPGA debug session (OpenOCD, GDB I-Class :3333 / C-Class :3334, gtkterm).
#   ./bringup.sh                pick a profile, log in (from .config/credentials/<profile>.env when saved), start
#   ./bringup.sh --reconfigure  search and ask every tool path again
#   ./bringup.sh --check        only log in and check the tool paths
#   ./bringup.sh --menu         ask for the profile this time even when auto-start is on
#   ./bringup.sh --auto-off     turn auto-start off (the profile is asked every run)
#   ./bringup.sh --linux        GDB :3333 loads the I-Class ELF, restores the Linux Image, continues
#   ./bringup.sh --cclass       GDB :3334 loads the C-Class ELF, continues
#   ./bringup.sh --both         both of the above: I-Class first, then C-Class, then both continue together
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
	-h|--help)     sed -n '2,10p' "$0"; exit 0 ;;
	"")            ;;
	*)             die "unknown option $1 (see --help)" ;;
esac
export RECONF CHECK_ONLY
export BRINGUP_GDB_RUN=$GDB_RUN

load_conf
if [ "$AUTO_OFF" = 1 ]; then AUTO_START=""; save_conf; say "auto-start is off - the profile is asked every run"; fi

# auto-start (set by answering y after a saved login): AUTO_START=1:<profile> in bringup.conf skips the profile question.
# A key pressed during the countdown (or --menu) asks for the profile instead.
BRINGUP_AUTO=0
a_prof=${AUTO_START#*:}
if [ -n "$AUTO_START" ] && [ -f "$HERE/profiles/$a_prof.mc" ] && [ "$FORCE_MENU" = 0 ] && [ "$RECONF" = 0 ] && [ "$CHECK_ONLY" = 0 ]; then
	k=""
	if [ -z "$GDB_RUN" ] && [ -t 0 ]; then
		w=${AUTO_WAIT:-2}; [[ $w =~ ^[0-9]+$ ]] || w=2
		if [ "$w" -gt 0 ]; then
			printf '\n  Tri-SoC FPGA debug session, profile %s - starting in %s s (any key = choose the profile) ' "$a_prof" "$w"
			read -r -s -n 1 -t "$w" k && k=menu; echo
		fi
	fi
	if [ "$k" != menu ]; then BRINGUP_AUTO=1; export BRINGUP_PROFILE=$a_prof; fi
elif [ -n "$AUTO_START" ] && [ ! -f "$HERE/profiles/$a_prof.mc" ]; then
	say "auto-start profile '$a_prof' is missing - asking for the profile"
fi
export BRINGUP_AUTO
[ -n "$GDB_RUN" ] && say "FPGA debug session, GDB run mode: $GDB_RUN"

# the FPGA tools live on the FPGA PC, so they are searched inside fpga.sh after the login
exec bash "$HERE/fpga.sh" $([ "$CHECK_ONLY" = 1 ] && echo --check)
