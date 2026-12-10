#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# lib/sanity/main.sh - automated sanity tests for a freshly programmed bitstream.
#
# Started for you:
#   ./bringup.sh -> 2   fpga.sh logs in, starts OpenOCD + GDB (no gtkterm) and calls  main.sh --session <profile>
#   ./bringup.sh sanity inside a running debug session (closes its gtkterm windows; Exit closes the whole session)
# Internal:
#   main.sh _engine <run.env>   the test engine, runs in the tmux window "sanity" (lib/sanity/menu.sh)
#
# Cores:  core 0 = I-Class = GDB :3333 = UART0      core 1 = C-Class = GDB :3334 = UART1
# Menu:   numbers tick/untick, a = run all, r/Enter = run ticked, n = untick all, p = port check,
#         u = UART AUTO search, x = EXIT.  During a test: s = stop this test, q = stop this run.
# Tests:  local/<name>.tests (profile key TESTS), written against lib/sanity/tests.sh - see docs/writing-tests.md.
#
# Module map (all sourced here):
#   tests.sh    add_test + tunables (the API a tests file uses)
#   rules.sh    rule parsing and judging          gdb.sh      GDB pane control, tohost, hart checks
#   uart.sh     captures, port check, AUTO search runners.sh  per-kind runners and verdicts
#   menu.sh     engine setup, menu, runs, report, exit
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=lib/fpga_common.sh
. "$ROOT/lib/fpga_common.sh"
# shellcheck source=lib/profiles.sh
. "$ROOT/lib/profiles.sh"
# shellcheck source=lib/sanity/tests.sh
. "$ROOT/lib/sanity/tests.sh"
# shellcheck source=lib/sanity/rules.sh
. "$ROOT/lib/sanity/rules.sh"
# shellcheck source=lib/sanity/gdb.sh
. "$ROOT/lib/sanity/gdb.sh"
# shellcheck source=lib/sanity/uart.sh
. "$ROOT/lib/sanity/uart.sh"
# shellcheck source=lib/sanity/runners.sh
. "$ROOT/lib/sanity/runners.sh"
# shellcheck source=lib/sanity/menu.sh
. "$ROOT/lib/sanity/menu.sh"

BAUDS="9600 19200 57600 115200 230400 460800 921600"   # choices for the manual UART setup

# tests_file_path <TESTS value>: absolute path of the tests file (SANITY_TESTS wins; relative = inside local/)
tests_file_path() {
	local t=${SANITY_TESTS:-${1:-sanity.tests}}
	case $t in /*) echo "$t" ;; *) echo "$LOCAL/$t" ;; esac
}
TESTS_FILE=$(tests_file_path "")

# =============================================================================================
# LAUNCHER: profile, test pack, ports, the tmux window  (runs in your terminal)
# =============================================================================================
wait_ports() {  # wait_ports <seconds>: THIS session's OpenOCD reported both GDB ports (fpga.sh writes .ocd_ok / .ocd_fail)
	local i
	for ((i = 0; i < $1 || i == 0; i++)); do
		[ -f "$SD/.ocd_fail" ] && { echo "  OpenOCD failed: $(cat "$SD/.ocd_fail")"; return 1; }
		[ -f "$SD/.ocd_ok" ] && return 0
		[ "$1" -gt 1 ] && sleep 1
	done
	return 1
}

choose_from() {  # choose_from <prompt> <default value> <items...>  -> CHOSEN
	local p=$1 def=$2 i dn=1 ans; shift 2
	local -a items=("$@")
	for i in "${!items[@]}"; do printf '    %d) %s\n' $((i + 1)) "${items[i]}"; [ "${items[i]}" = "$def" ] && dn=$((i + 1)); done
	while :; do
		read -r -p "  $p [$dn]: " ans || die "input closed"
		ans=${ans:-$dn}
		if [[ $ans =~ ^[0-9]+$ ]] && ans=$((10#$ans)) && [ "$ans" -ge 1 ] && [ "$ans" -le "${#items[@]}" ]; then CHOSEN=${items[ans-1]}; return; fi
		echo "  type a number from the list"
	done
}

load_tests() {  # source TESTS_FILE; die with a hint when it is missing or empty
	[ -f "$TESTS_FILE" ] || die "tests file $TESTS_FILE not found (profile key TESTS; start from examples/sanity.tests.example)"
	# shellcheck disable=SC1090
	. "$TESTS_FILE"
	[ "${#T_ID[@]}" -gt 0 ] || die "${TESTS_FILE##*/} defines no tests (add_test ...)"
	[ -n "$PACK_MARKER" ] || die "${TESTS_FILE##*/} must set PACK_MARKER (a folder name inside the test pack)"
}

resolve_pack() {  # SANITY_DIR from the profile, checked on the FPGA PC; searched and picked when missing or wrong
	local tries=0
	while :; do
		if [ -n "${SANITY_DIR:-}" ] && ! target_sh "[ -e '$SANITY_DIR/$PACK_MARKER' ]"; then
			echo "  '$SANITY_DIR' does not hold '$PACK_MARKER' - not the test pack"; SANITY_DIR=""
		fi
		[ -n "${SANITY_DIR:-}" ] && break
		tries=$((tries + 1)); [ "$tries" -le 3 ] || die "no valid test pack selected"
		pick_path "SANITY_DIR|Sanity test pack: the folder on the FPGA PC that holds '$PACK_MARKER'|dir:$PACK_MARKER|dir|sanity|0" 1 1
	done
}

sanity_die_log() { status "$SD" "SANITY: could not start - $1"; }   # DIE_HOOK: the session folder says why sanity did not start

UART_AUTO=0
pick_ports() {  # UART setup menu: AUTO (search every port x baud once the cores can print) / manual / as saved
	local PORTS saved=0 def ans
	mapfile -t PORTS < <(target_sh "ls ${SANITY_PORT_GLOB:-/dev/ttyUSB* /dev/ttyACM*} 2>/dev/null")
	[ "${#PORTS[@]}" -ge 1 ] || die "no serial ports on the FPGA PC (${SANITY_PORT_GLOB:-/dev/ttyUSB* /dev/ttyACM*})"
	if [ -n "$UART0" ] && [ -n "$UART1" ] && printf '%s\n' "${PORTS[@]}" | grep -qxF "$UART0" \
	   && printf '%s\n' "${PORTS[@]}" | grep -qxF "$UART1"; then saved=1; fi
	def=1; [ $saved = 1 ] && [ "$PORTS_OK" = 1 ] && def=3
	echo; say "serial ports on the FPGA PC: ${PORTS[*]}"
	echo "    1) AUTO   - try every port at every baud; the cores print, the readable text decides (saved to the profile)"
	echo "    2) manual - pick UART0 / UART1 / baud yourself"
	[ $saved = 1 ] && echo "    3) saved  - UART0 (I-Class) $UART0, UART1 (C-Class) $UART1 @$BAUD$([ "$PORTS_OK" = 1 ] && echo ', checked' || echo ', not checked')"
	while :; do
		read -r -p "  UART setup [$def]: " ans || die "input closed"; ans=${ans:-$def}
		case $ans in 1|2) break ;; 3) [ $saved = 1 ] && break ;; esac
		echo "  type 1, 2$([ $saved = 1 ] && echo ' or 3')"
	done
	case $ans in
		3) say "ports from the profile: UART0 (I-Class) $UART0, UART1 (C-Class) $UART1 @$BAUD"; return ;;
		1) UART_AUTO=1; PORTS_OK=0
		   printf '%s\n' "${PORTS[@]}" | grep -qxF "${UART0:-none}" || UART0=${PORTS[0]}           # provisional until the search
		   printf '%s\n' "${PORTS[@]}" | grep -qxF "${UART1:-none}" || UART1=${PORTS[1]:-${PORTS[0]}}
		   say "AUTO: the search runs once OpenOCD and both GDBs are ready"; return ;;
	esac
	[ "${#PORTS[@]}" -ge 2 ] || die "manual setup needs two serial ports, found ${#PORTS[@]}: ${PORTS[*]} (use AUTO)"
	PORTS_OK=0
	echo; say "serial ports on the FPGA PC (the port check confirms or swaps them before the first test):"
	choose_from "UART0 (I-Class) port" "$UART0" "${PORTS[@]}"; UART0=$CHOSEN
	choose_from "UART1 (C-Class) port" "${UART1:-${PORTS[1]}}" "${PORTS[@]}"; UART1=$CHOSEN
	[ "$UART0" != "$UART1" ] || die "UART0 and UART1 must be different ports"
	# shellcheck disable=SC2086
	choose_from "baud" "$BAUD" $BAUDS; BAUD=$CHOSEN
}

tail_cmd() {  # command that shows a capture file live (in a tmux pane)
	if use_ssh; then echo "ssh ${SSH_OPTS[*]} $(ssh_host) 'tail -n +1 -F $RLOG/sanity/$1.cap'"
	else echo "tail -n +1 -F '$RLOG/sanity/$1.cap'"; fi
}

launcher() {  # launcher <session|standalone>
	local mode=$1 ENG
	command -v tmux >/dev/null || die "tmux not found"
	tmux has-session -t "$SESSION" 2>/dev/null || die "no FPGA session is running - start ./bringup.sh first"
	if [ ! -f "$STATE" ] || [ ! -f "$RSTATE" ] || [ ! -f "$PANES" ]; then die "the FPGA session did not leave its state files - restart it"; fi
	tmux list-windows -t "$SESSION" -F '#W' | grep -qx sanity && die "a sanity window is already open (tmux window 'sanity')"
	SD=$(cat "$STATE"); RLOG=$(cat "$RSTATE")
	[ -d "$SD" ] || die "session folder $SD is gone"
	DIE_HOOK=sanity_die_log           # from here on a fatal error is also written to status.log
	[ -n "${PROFILE:-}" ] || pick_profile
	profile_load "$PROFILE"
	TESTS_FILE=$(tests_file_path "$TESTS")
	load_tests
	say "tests: ${TESTS_FILE##*/} (${#T_ID[@]} tests)$([ -n "${SANITY_TESTS:-}" ] && echo ' - from SANITY_TESTS')"

	say "waiting for OpenOCD (GDB port(s) $(CORE_PORTS)) ..."
	wait_ports "$([ "$mode" = session ] && echo 90 || echo 3)" || die "$([ -f "$SD/.ocd_fail" ] && cat "$SD/.ocd_fail" || echo "OpenOCD is not listening on $(CORE_PORTS) - check the OpenOCD pane / openocd.log")"
	resolve_pack
	pick_ports
	profile_save "$PROFILE"

	if [ "$mode" = standalone ]; then
		echo; echo "  This closes the two gtkterm windows of the debug session (the sanity tool reads the ports itself)."
		echo "  Exit in the sanity menu closes the whole session."
		read -r -p "  Continue? [y/N] " ans || die "input closed"
		[[ $ans =~ ^[Yy] ]] || die "cancelled"
	fi

	mkdir -p "$SD/sanity"
	target_sh "mkdir -p '$RLOG/sanity'; for f in cap0.cap cap1.cap cap0.err cap1.err; do : > '$RLOG/sanity/'\$f; done"
	printf 'PROFILE=%q\nSD=%q\nRLOG=%q\nTESTS_FILE=%q\nREMOTE=%q\nUART_AUTO=%q\n' "$PROFILE" "$SD" "$RLOG" "$TESTS_FILE" \
		"$([ -S "$SOCK" ] && echo 1 || echo 0)" "$UART_AUTO" > "$SD/sanity/run.env"

	ENG=$(tmux new-window -t "$SESSION" -n sanity -P -F '#{pane_id}' "bash '$ROOT/lib/sanity/main.sh' _engine '$SD/sanity/run.env'") || die "could not open the sanity window"
	U0=$(tmux split-window -h -l 55% -t "$ENG" -P -F '#{pane_id}' "$(tail_cmd cap0)")
	U1=$(tmux split-window -v -t "$U0" -P -F '#{pane_id}' "$(tail_cmd cap1)")
	tmux_look "$SESSION:sanity"
	tmux set-option -p -t "$ENG" @name "SANITY TESTS   (s = stop test   q = stop run)"
	if conly; then
		tmux set-option -p -t "$U0" @name "UART | C-Class only | $UART1 @$BAUD (live)"
		tmux set-option -p -t "$U1" @name "(same UART - C-Class only)"
	else
		tmux set-option -p -t "$U0" @name "UART0 | I-Class | $UART0 @$BAUD (live)"
		tmux set-option -p -t "$U1" @name "UART1 | C-Class | $UART1 @$BAUD (live)"
	fi
	printf 'U0PANE=%q\nU1PANE=%q\nSTANDALONE=%q\n' "$U0" "$U1" "$([ "$mode" = standalone ] && echo 1 || echo 0)" >> "$SD/sanity/run.env"
	tmux select-pane -t "$ENG"
	tmux select-window -t "$SESSION:sanity"
	if [ "$mode" = standalone ]; then
		if [ -z "${TMUX:-}" ]; then tmux attach -t "$SESSION"; else tmux switch-client -t "$SESSION"; fi
	fi
}

# ---------------------------------------------------------------------------
case "${1:-}" in
	_engine)    engine "$2"; exit $? ;;
	--session)  PROFILE=$2; launcher session ;;
	-h|--help)  sed -n '4,20p' "$0" | sed 's/^# \{0,1\}//' ;;
	"")         launcher standalone ;;
	*)          die "unknown option $1 (see --help)" ;;
esac
