#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# lib/fpga.sh - one FPGA session: login, sudo, tool check, start-up cleanup, OpenOCD + GDB in tmux.
# Started by ./bringup.sh (menu 1, 2 or 4); not meant to be run by hand.
#
#   fpga.sh [--check] [--sanity | --evidence]
#       --check     login + tool check only
#       --sanity    menu 2: no gtkterm; opens the sanity test menu (lib/sanity/main.sh) in a tmux window
#       --evidence  menu 4: debug-module evidence capture (lib/evidence.sh), no panes
#   fpga.sh stop    full exit: collect logs, close gtkterm, OpenOCD, GDB, tmux and the ssh connection
#
# Layout (tmux session "fpga_bringup", window "status"): OpenOCD on top, GDB core 0 | GDB core 1 below.
# Debug mode adds one gtkterm window per UART on the FPGA PC.
# Exit while running: Ctrl-b Q inside tmux, Ctrl-b d then "quit", or ./bringup.sh stop.
# The log folder, the IP and the password are asked every run; the IP and password are never saved.
#
# Interactive script: it uses set -u but not set -e, because many probes are expected to fail
# (a missing file, a port not up yet) and are checked explicitly.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=lib/fpga_common.sh
. "$ROOT/lib/fpga_common.sh"
load_conf

SELF=$(readlink -f "${BASH_SOURCE[0]}")
STOP_HINT="$ROOT/bringup.sh stop"

pane_cmd() {  # pane_cmd <rc name>: command line (for a tmux pane) that opens a shell on the FPGA PC with that rc file
	local rc="bash --rcfile $RDIR/$1.rc -i"
	if [ -n "$FPGA_HOST" ]; then echo "ssh ${SSH_OPTS[*]} -X -t $FPGA_HOST $rc"; else echo "$rc"; fi
}
run_rc() {  # run_rc <rc name>: same shell, run here in the foreground (used for the mount command)
	if [ -n "$FPGA_HOST" ]; then ssh "${SSH_OPTS[@]}" -X -t "$FPGA_HOST" bash --rcfile "$RDIR/$1.rc" -i
	else bash --rcfile "$RDIR/$1.rc" -i; fi
}

# ---- logs: copy what the FPGA PC wrote into the session folder, write SUMMARY.txt ----
collect_logs() {  # collect_logs <session-folder> <log-folder-on-FPGA-PC>
	local SD=$1 RLOG=$2 n dest f
	for n in uart0 uart1 gdb_cpu0 gdb_cpu1; do
		dest=$SD/$n.log; case $n in gdb_*) dest=$SD/${n}_clean.log ;; esac
		target_sh "cat '$RLOG/$n.log' 2>/dev/null" > "$dest.part" 2>/dev/null && [ -s "$dest.part" ] && mv -f "$dest.part" "$dest"
		rm -f "$dest.part"
	done
	if [ -d "$SD/sanity" ]; then                               # safety net: the raw sanity captures, before the remote folder is deleted
		for n in 0 1; do
			[ -s "$SD/sanity/uart${n}_full.log" ] && continue
			target_sh "cat '$RLOG/sanity/cap$n.cap' 2>/dev/null" | tr -d '\r\000' > "$SD/sanity/uart${n}_full.log.part" 2>/dev/null
			if [ -s "$SD/sanity/uart${n}_full.log.part" ]; then mv -f "$SD/sanity/uart${n}_full.log.part" "$SD/sanity/uart${n}_full.log"; else rm -f "$SD/sanity/uart${n}_full.log.part"; fi
		done
	fi
	for n in uart0 uart1; do                                   # sanity mode: its UART captures are the session's UART logs
		[ -s "$SD/$n.log" ] || [ ! -s "$SD/sanity/${n}_full.log" ] || mv -f "$SD/sanity/${n}_full.log" "$SD/$n.log"
	done
	if [ -f "$SD/.single_uart" ] && [ -s "$SD/uart0.log" ] && [ ! -s "$SD/uart1.log" ]; then   # one shared UART: both cores in one log
		cp -f "$SD/uart0.log" "$SD/uart1.log"
	fi
	{
		echo "Session : $SD"
		echo "Stopped : $(date '+%F %T')"
		echo
		[ -f "$SD/.evidence" ] || for f in status.log openocd.log gdb_cpu0.log gdb_cpu1.log gdb_cpu0_clean.log gdb_cpu1_clean.log uart0.log uart1.log $([ -d "$SD/sanity" ] && echo sanity/report.txt); do
			if [ -s "$SD/$f" ]; then printf '  %-20s %s bytes%s\n' "$f" "$(stat -c %s "$SD/$f")" "$([ "$f" = uart1.log ] && [ -f "$SD/.single_uart" ] && echo '  (same UART as uart0.log - single-UART bitstream)')"
			else printf '  %-20s MISSING\n' "$f"; fi
		done
		[ -f "$SD/.evidence" ] && { echo; echo "  evidence: $(find "$SD" -maxdepth 1 -name 'evidence_*.zip' | sort | tail -n 1)"; echo "  summary : $SD/evidence/summary.md"; }
		[ -f "$SD/.evidence" ] || for n in uart0 uart1; do
			[ -s "$SD/$n.log" ] || { echo; echo "WARNING: nothing recorded for $n.log (no output, or the logging relay was not running; manual gtkterm save path was $RLOG/$n.log)"; }
		done
	} > "$SD/SUMMARY.txt"
}

uart_saved() {  # uart_saved <log-folder-on-FPGA-PC>: true when the gtkterm log(s) exist and are not empty (one with a shared UART)
	if [ -f "$SD/.single_uart" ]; then target_sh "[ -s '$1/uart0.log' ]"; else target_sh "[ -s '$1/uart0.log' ] && [ -s '$1/uart1.log' ]"; fi
}

# ---- the single full exit ----
stop_body() {
	local SD RLOG
	: > "$STOPPING"                                                          # tells a running sanity engine that a full stop is underway
	SD=$(cat "$STATE" 2>/dev/null); RLOG=$(cat "$RSTATE" 2>/dev/null)
	if [ -d "$SD" ] && [ -f "$SD/.test_running" ]; then                     # 0. a sanity test is running: let it judge and save first
		: > "$SD/.stop_req"; say "a sanity test is running - waiting for its verdict and UART log (up to 30 s) ..."
		for _ in $(seq 30); do [ -f "$SD/.judged" ] && break; sleep 1; done
		if [ -f "$SD/.judged" ]; then say "verdict recorded in sanity/report.txt"
		else say "no verdict after 30 s - saving the raw UART capture instead"; fi
	fi
	[ -d "$SD" ] && [ -n "$RLOG" ] && collect_logs "$SD" "$RLOG"           # 1. logs first, while gtkterm and ssh are still alive
	target_sh "$(pidfile_kill_sh 'gt_*.pid' 'cap_*.pid' 'relay_*.pid')" 2>/dev/null   # 2. gtkterm windows, relays, sanity captures
	case $RLOG in "$REMOTE_LOGS"/?*) target_sh "rm -rf '$RLOG'" 2>/dev/null ;; esac   # 2b. nothing of this run stays on the FPGA PC
	[ -d "$SD" ] && rm -f "$SD/gtkterm_uart0.out" "$SD/gtkterm_uart1.out" "$SD/.ready" "$SD/.stop_req" "$SD/.judged" "$SD/.test_running"   # not needed after the run
	tmux unbind-key -T prefix Q 2>/dev/null
	tmux kill-session -t "$SESSION" 2>/dev/null && say "tmux session stopped (OpenOCD and both GDBs closed)"   # 3.
	[ -d "$SD" ] && status "$SD" "SESSION: stopped"
	if [ -S "$SOCK" ]; then                                                  # 4. password file on the FPGA PC, ssh connection
		target_sh "rm -rf $RDIR" 2>/dev/null
		ssh -o ControlPath="$SOCK" -O exit bringup-target 2>/dev/null
	fi
	rm -rf "$RDIR" "$STATE" "$RSTATE" "$PANES" 2>/dev/null
	if [ -d "$SD" ]; then echo; say "session folder: $SD"; sed 's/^/    /' "$SD/SUMMARY.txt" 2>/dev/null; fi
	rm -f "$STOPPING"
	return 0
}
do_stop()       { ( flock -n 9 || exit 0; stop_body ) 9>"$LOCKF"; }      # a second stop while one runs does nothing
wait_stop_done(){ ( flock -w 120 9 ) 9>"$LOCKF"; }                      # wait for a running stop (e.g. from the Ctrl-b Q hotkey)

[ "${1:-}" = stop ] && { do_stop; exit 0; }
CHECK_ONLY=0; SANITY_MODE=0; EVIDENCE_MODE=0
for a in "$@"; do
	case $a in
		--check)    CHECK_ONLY=1 ;;
		--sanity)   SANITY_MODE=1 ;;
		--evidence) EVIDENCE_MODE=1 ;;
		*)          die "fpga.sh: unknown option $a" ;;
	esac
done
NEED_GUI=1; [ "$SANITY_MODE$EVIDENCE_MODE" = 00 ] || NEED_GUI=0   # gtkterm / X display only in debug mode
tmux has-session -t "$SESSION" 2>/dev/null && die "session '$SESSION' already running: tmux attach -t $SESSION   (or: $STOP_HINT)"
command -v tmux >/dev/null || die "tmux not found: sudo apt install tmux"
rm -f "$STATE" "$RSTATE" "$PANES" "$STOPPING"      # leftovers of a crashed run must not be mistaken for this one

# ---- 1. profile (log folder, UART ports), IP, password (IP and password every run) ----
echo
# shellcheck source=lib/profiles.sh
. "$ROOT/lib/profiles.sh"
if [ "$CHECK_ONLY" = 0 ]; then
	pick_profile
	if [ -n "$LOG_ROOT" ] && mkdir -p "$LOG_ROOT" 2>/dev/null && [ -w "$LOG_ROOT" ]; then
		LAST_LOG_ROOT=$LOG_ROOT; save_conf; derive; say "log folder: $LOG_ROOT"
	else
		ask_log_root
		profile_load "$PROFILE"; LOG_ROOT=$LAST_LOG_ROOT; profile_save "$PROFILE"; derive
	fi
else
	ask_log_root
fi
read -r -p "  FPGA PC as user@ip (blank = this PC): " FPGA_HOST
if [ -n "$FPGA_HOST" ] && [[ $FPGA_HOST != *@* ]]; then
	read -r -p "  user name on $FPGA_HOST: " u; FPGA_HOST=$u@$FPGA_HOST
fi
load_host_conf "${FPGA_HOST:-local}"   # each FPGA PC keeps its own tool paths
PW=""
if [ -n "$FPGA_HOST" ]; then   # remote: the ssh login password. Local (blank IP): no login, so nothing to ask here.
	while [ -z "$PW" ]; do
		read -r -s -p "  ssh login password for $FPGA_HOST: " PW || die "input closed"; echo
		[ -n "$PW" ] || echo "  the password cannot be empty"
	done
fi

KEEP=0
trap '[ "$KEEP" = 1 ] || do_stop' EXIT

rm -f "$SOCK"
if [ -n "$FPGA_HOST" ]; then
	ASK=$(mktemp); chmod 700 "$ASK"
	# shellcheck disable=SC2016  # $BRINGUP_PW expands when ssh runs the askpass script
	printf '#!/bin/sh\necho "$BRINGUP_PW"\n' > "$ASK"
	BRINGUP_PW="$PW" SSH_ASKPASS="$ASK" SSH_ASKPASS_REQUIRE=force ssh -X -M -fN "${SSH_OPTS[@]}" "$FPGA_HOST" \
		|| { rm -f "$ASK"; die "ssh login failed"; }
	rm -f "$ASK"
	say "ssh connection up (reused by every pane and window, no more password prompts)"
fi

# ---- sudo: asked only when the FPGA PC really needs a password, verified before anything starts ----
HAVE_ASKPASS=0; SUDO_STATE=""
sudo_ok()         { printf '%s\n' "$1" | target_in "sudo -S -k -p '' true" >/dev/null 2>&1; }
install_askpass() {  # the password sits in RAM on the FPGA PC (mode 700) and is deleted by the exit
	target_in "umask 077; mkdir -p $RDIR; cat > $RDIR/pw" <<<"$1"
	target_sh "umask 077; printf '#!/bin/sh\ncat $RDIR/pw\n' > $RDIR/askpass; chmod 700 $RDIR/askpass"
	HAVE_ASKPASS=1
}
setup_sudo() {
	local who=${FPGA_HOST:-"$USER on this PC"} a spw tries=0
	target_sh "umask 077; mkdir -p $RDIR"
	if target_sh "sudo -k -n true" >/dev/null 2>&1; then   # -k: a cached ticket would not carry over to the other terminals
		SUDO_STATE="passwordless"; say "sudo needs no password on the FPGA PC"; return 0
	fi
	if [ -n "$PW" ]; then
		read -r -p "  sudo needs a password. Same as the login password? [Y/n] " a || die "input closed"
		if [[ ! $a =~ ^[Nn] ]]; then
			if sudo_ok "$PW"; then install_askpass "$PW"; SUDO_STATE="password verified"; return 0; fi
			echo "  sudo did not accept the login password"
		fi
	else
		say "sudo needs a password on this PC"
	fi
	while [ "$tries" -lt 3 ]; do
		read -r -s -p "  sudo password for $who: " spw || die "input closed"; echo
		[ -n "$spw" ] || { echo "  the password cannot be empty"; continue; }
		tries=$((tries + 1))
		if sudo_ok "$spw"; then install_askpass "$spw"; SUDO_STATE="password verified"; return 0; fi
		echo "  sudo did not accept that password ($tries/3)"
	done
	die "sudo did not accept the password - nothing was started"
}
setup_sudo
unset PW spw

# ---- 2. find the tools on the FPGA PC (asks only for what it cannot resolve), then the PASS/FAIL table ----
resolve_paths fpga
check_group fpga 1 || exit 1
derive
[ "$CHECK_ONLY" = 1 ] && exit 0

# ---- 3. dated session folder here, matching log folder on the FPGA PC ----
SD=$(new_session "$FPGA_LOGS" fpga)
RLOG=$REMOTE_LOGS/$(basename "$SD")
echo "$RLOG" > "$RSTATE"
target_sh "mkdir -p '$RLOG'"
status "$SD" "SESSION: start ($([ -n "$FPGA_HOST" ] && echo remote || echo local)$([ "$SANITY_MODE" = 1 ] && echo ", sanity mode, profile $(basename "$PROFILE" .mc)")$([ "$EVIDENCE_MODE" = 1 ] && echo ", debug evidence, profile $(basename "$PROFILE" .mc)"))"
status "$SD" "SUDO: $SUDO_STATE"
say "logs: $SD"

# ---- 4. rc files on the FPGA PC (load ~/.bashrc aliases, make sudo use the askpass) ----
ENV_LINE=":"; has_val FPGA_ENV_SCRIPT && ENV_LINE="[ -f '$FPGA_ENV_SCRIPT' ] && . '$FPGA_ENV_SCRIPT'"
SUDO_RC=":"; ASKPASS_ENV=""; SUDO_A=""   # with a stored password sudo runs as 'sudo -A'; if sudo is passwordless plain sudo is used
if [ "$HAVE_ASKPASS" = 1 ]; then
	SUDO_RC="export SUDO_ASKPASS=$RDIR/askpass"$'\n''sudo() { command sudo -A "$@"; }'
	ASKPASS_ENV="SUDO_ASKPASS=$RDIR/askpass "; SUDO_A="-A"
fi
# stale OpenOCDs / relays / gtkterms (ours or anyone's) would hold the J-Link or answer on the GDB ports instead of ours
clean_fpga_pc || die "the JTAG adapter or a debug port is still in use on the FPGA PC (see above) - nothing was started"
rm -f "$SD/.ocd_ok" "$SD/.ocd_fail" "$SD/.ccore"

# ---- menu 4: debug-module evidence for the RTL designer (no panes, no mount, no probe) ----
if [ "$EVIDENCE_MODE" = 1 ]; then
	# shellcheck source=lib/evidence.sh
	. "$ROOT/lib/evidence.sh"
	run_evidence
	exit 0                                                  # the EXIT trap does the full stop (ssh link, files on the FPGA PC)
fi

# ---- single-core bitstream (profile CORES=c): one-target copy of the OpenOCD config, then find the C-Class hart ----
if [ "${CORES:-both}" = c ]; then
	: > "$SD/.ccore"
	CC_CFG=$RLOG/ocd_ccore.cfg
	ORIG_CFG=$(target_sh "cat '$FPGA_OPENOCD_CFG'" 2>/dev/null) || die "could not read the OpenOCD config $FPGA_OPENOCD_CFG on the FPGA PC"
	mk_cc_cfg() {  # mk_cc_cfg <coreid>: write the one-target config on the FPGA PC and a copy in the session folder
		single_cfg "$1" <<<"$ORIG_CFG" > "$SD/ocd_ccore.cfg" || return 1
		target_in "cat > '$CC_CFG'" < "$SD/ocd_ccore.cfg"
	}
	mk_cc_cfg 0 || die "CORES=c: $FPGA_OPENOCD_CFG does not have exactly two 'target create' lines - make a single-core config by hand and set FPGA_OPENOCD_CFG to it (bringup.conf)"
	OCD_SEARCH="-s '$FPGA_OPENOCD_DIR' -s '$(dirname "$FPGA_OPENOCD_CFG")'"   # the copy lives in the log folder; relative 'source' lines still resolve
	probe_core() {  # probe_core <coreid>: short OpenOCD run (init + shutdown); 0 when the C-Class is examined and halted
		local log="$SD/ocd_probe$1.log"
		mk_cc_cfg "$1" || return 1
		target_sh "cd '$FPGA_OPENOCD_DIR' && ${ASKPASS_ENV}sudo $SUDO_A timeout 25 ./$(basename "$FPGA_OPENOCD_BIN") $OCD_SEARCH -f '$CC_CFG' -c 'init; shutdown'" > "$log" 2>&1
		case $(ocd_verdict "$log" "$GDB_PORT_C") in FAIL:*) return 1 ;; esac
		grep -q 'Examination succeed' "$log"
	}
	CID=""
	case ${CORE_ID:-auto} in 0|1) say "C-Class only: trying the saved hart $CORE_ID"; probe_core "$CORE_ID" && CID=$CORE_ID ;; esac
	if [ -z "$CID" ]; then
		for c in 0 1; do
			[ "$c" = "${CORE_ID:-auto}" ] && continue
			say "C-Class only: probing hart $c ..."
			probe_core "$c" && { CID=$c; break; }
		done
	fi
	if [ -z "$CID" ]; then
		why=$(grep -m1 -E 'Unable to halt|failed to halt|Examination failed|does not exist|nonexistent|Error:' "$SD/ocd_probe0.log" 2>/dev/null | cut -c1-120)
		msg="the C-Class does not halt on hart 0 or 1 (${why:-see ocd_probe0.log / ocd_probe1.log}) - re-program + reset the FPGA; if it still fails right after programming, the bitstream or its boot code keeps the core busy (menu 4 captures evidence for the RTL designer)"
		status "$SD" "OPENOCD: failed - $msg"; echo "$msg" > "$SD/.ocd_fail"
		die "$msg"
	fi
	mk_cc_cfg "$CID"
	[ "${CORE_ID:-auto}" = "$CID" ] || { CORE_ID=$CID; profile_save "$PROFILE"; }
	FPGA_OPENOCD_CMD="sudo ./$(basename "$FPGA_OPENOCD_BIN") $OCD_SEARCH -f $CC_CFG"
	status "$SD" "OPENOCD: C-Class only - hart $CID (saved as CORE_ID), one-target config ocd_ccore.cfg, GDB :$GDB_PORT_C"
	say "C-Class answers on hart $CID - OpenOCD runs with the one-target config (copy: $SD/ocd_ccore.cfg)"
fi
mkrc() {  # mkrc <name> <commands>
	target_in "cat > $RDIR/$1.rc" <<EOF
[ -f ~/.bashrc ] && . ~/.bashrc
shopt -s expand_aliases
${SUDO_RC}
${ENV_LINE}
$2
EOF
}
wait_port_cmd() { echo "for i in \$(seq 120); do ss -ltn | grep -q ':$1 ' && break; sleep 1; done"; }   # shell line: wait for a port
gdb_cmd() {  # gdb_cmd <cpu number> <port>: GDB also writes its own clean transcript (commands + output) on the FPGA PC
	echo "'$FPGA_GDB_BIN' -ex 'set logging file $RLOG/gdb_cpu$1.log' -ex 'set logging overwrite off' -ex 'set logging enabled on' -ex 'set trace-commands on' -ex 'set remotetimeout unlimited' -ex 'target remote localhost:$2'"
}
MOUNT_CMD=""; has_val FPGA_MOUNT_CMD && MOUNT_CMD=$FPGA_MOUNT_CMD
mountpoint_of() { printf '%s' "$1" | sed -n 's/.*mount[^&;|]* \([^ &;|]*\)$/\1/p'; }   # last word of the mount command
mkrc setup "${MOUNT_CMD}
exit"
mkrc ocd   "cd '$FPGA_OPENOCD_DIR' && $FPGA_OPENOCD_CMD"
[ "${CORES:-both}" = c ] || mkrc gdb0 "$(wait_port_cmd "$GDB_PORT_I")
$(gdb_cmd 0 "$GDB_PORT_I")"
mkrc gdb1 "$(wait_port_cmd "$GDB_PORT_C")
$(gdb_cmd 1 "$GDB_PORT_C")"

# ---- 5. mount shared tools (needs the sudo askpass, so run it before the panes) ----
if [ -n "$MOUNT_CMD" ]; then
	MP=$(mountpoint_of "$MOUNT_CMD")
	if [ -n "$MP" ] && target_sh "findmnt -rn '$MP' >/dev/null"; then
		say "$MP is already mounted - skipping the mount command"
	else
		say "running: $MOUNT_CMD"
		run_rc setup || true
	fi
fi

# ---- 6. primary tmux window ----
OCD=$(tmux new-session -d -s "$SESSION" -n status -x 240 -y 60 -P -F '#{pane_id}' "$(pane_wrap "$SD" "$(pane_cmd ocd)")") || die "tmux failed to start"
tmux set-option -t "$SESSION" mouse on
tmux set-option -t "$SESSION" status-right-length 60
tmux set-option -t "$SESSION" status-right " Ctrl-b Q = stop all + save logs "
tmux bind-key -T prefix Q confirm-before -p "Stop EVERYTHING? Save the gtkterm logs first! (y/n)" "run-shell -b \"bash '$SELF' stop\""
if [ "${CORES:-both}" = c ]; then                     # single-core bitstream: no I-Class GDB
	G0=""
	G1=$(tmux split-window -v -l 70% -t "$OCD" -P -F '#{pane_id}' "$(pane_wrap "$SD" "$(pane_cmd gdb1)")")
else
	G0=$(tmux split-window -v -l 70% -t "$OCD" -P -F '#{pane_id}' "$(pane_wrap "$SD" "$(pane_cmd gdb0)")")
	G1=$(tmux split-window -h -t "$G0" -P -F '#{pane_id}' "$(pane_wrap "$SD" "$(pane_cmd gdb1)")")
fi
tmux_look "$SESSION:status"
label "$OCD" "OpenOCD$([ "${CORES:-both}" = c ] && echo ' (C-Class only)')" colour58 openocd  "$SD"
[ -n "$G0" ] && label "$G0"  "GDB I-Class :$GDB_PORT_I" colour17 gdb_cpu0 "$SD"
label "$G1"  "GDB C-Class :$GDB_PORT_C" colour22 gdb_cpu1 "$SD"
touch "$SD/.ready"   # panes start only now, so the logs miss nothing
printf 'OCD=%q\nG0=%q\nG1=%q\nHAVE_ASKPASS=%q\n' "$OCD" "$G0" "$G1" "$HAVE_ASKPASS" > "$PANES"   # read by the sanity engine

# ---- 7. the two gtkterm GUI windows (port and baud are set by hand in each window) ----
MANUAL_UART=0
if [ "$SANITY_MODE" = 0 ]; then                       # sanity mode reads the ports itself
	SINGLE=0; { [ "${UART_MODE:-dual}" = single ] || { [ -n "$UART0" ] && [ "$UART0" = "$UART1" ]; }; } && SINGLE=1
	if [ "$SINGLE" = 1 ]; then                        # one shared UART: one relay, one gtkterm (two readers would split the bytes)
		: > "$SD/.single_uart"
		if [ "${RELAY_OK:-0}" = 1 ] && [ -n "$UART0" ] && target_sh "[ -e '$UART0' ]"; then
			start_relay uart0 "$UART0" "$BAUD" "$RLOG"
			for _ in $(seq 10); do target_sh "[ -e '$RLOG/uart0.pty' ]" && break; sleep 0.5; done
		fi
		if target_sh "[ -e '$RLOG/uart0.pty' ]"; then
			launch_gtkterm uart0 "$RLOG/uart0.pty" "$BAUD"
			status "$SD" "UART: one shared UART $UART0 @ $BAUD ($([ "${CORES:-both}" = c ] && echo 'C-Class only' || echo 'I-Class + C-Class')), logged automatically as uart0.log"
		else
			MANUAL_UART=1; launch_gtkterm uart0
			status "$SD" "UART: one shared UART, no logging relay - save the gtkterm output by hand"
		fi
	elif [ "${RELAY_OK:-0}" = 1 ] && [ -n "$UART0" ] && [ -n "$UART1" ] && target_sh "[ -e '$UART0' ] && [ -e '$UART1' ]"; then
		start_relay uart0 "$UART0" "$BAUD" "$RLOG"; start_relay uart1 "$UART1" "$BAUD" "$RLOG"
		for _ in $(seq 10); do target_sh "[ -e '$RLOG/uart0.pty' ] && [ -e '$RLOG/uart1.pty' ]" && break; sleep 0.5; done
	fi
	if [ "$SINGLE" = 1 ]; then :
	elif target_sh "[ -e '$RLOG/uart0.pty' ] && [ -e '$RLOG/uart1.pty' ]"; then
		launch_gtkterm uart0 "$RLOG/uart0.pty" "$BAUD"; launch_gtkterm uart1 "$RLOG/uart1.pty" "$BAUD"
		status "$SD" "UART: logged automatically - UART0 (I-Class) $UART0, UART1 (C-Class) $UART1 @ $BAUD"
	else
		MANUAL_UART=1; launch_gtkterm uart0; launch_gtkterm uart1
		status "$SD" "UART: no logging relay (socat missing, ports not in the profile, or relay failed) - save gtkterm output by hand"
	fi
fi

# OpenOCD is "up" only when THIS session's OpenOCD says so in its own log, stays free of fatal errors for a settle time,
# and is still running on the FPGA PC (a port that answers could be a stale server; "Listening" can come just before a crash)
OCD_NAME=$(basename "${FPGA_OPENOCD_BIN:-openocd}")
ocd_failed() {
	status "$SD" "OPENOCD: failed - $1"; echo "$1" > "$SD/.ocd_fail"
	tmux display-message -d 20000 -t "$SESSION" "OpenOCD failed: $1" 2>/dev/null
}
( v=WAIT
  for _ in $(seq 120); do
	v=$(ocd_verdict "$SD/openocd.log" "$(CORE_PORTS)")
	case $v in FAIL:*) ocd_failed "${v#FAIL:}"; exit 0 ;; UP) break ;; esac
	sleep 2
  done
  [ "$v" = UP ] || { ocd_failed "GDB ports not up after 240 s - see openocd.log (sudo, JTAG cable or config?)"; exit 0; }
  sleep 3                                                     # settle: a crash right after "Listening" shows up here
  v=$(ocd_verdict "$SD/openocd.log" "$(CORE_PORTS)")
  case $v in FAIL:*) ocd_failed "${v#FAIL:}"; exit 0 ;; esac
  target_sh "pgrep -f '$OCD_NAME -f' >/dev/null" || { ocd_failed "OpenOCD exited right after starting - see openocd.log"; exit 0; }
  for p in $(CORE_PORTS); do status "$SD" "OPENOCD: GDB port $p up"; done
  : > "$SD/.ocd_ok"
) >/dev/null 2>&1 &
disown

if [ "$SANITY_MODE" = 1 ]; then
	echo
	echo "  sanity mode: window 'sanity' = test menu + UART0 (I-Class) / UART1 (C-Class); window 'status' = OpenOCD + both GDBs"
	echo "  EXIT everything: x in the sanity menu (or Ctrl-b Q, or $STOP_HINT)"
	echo
	trap : INT                                          # Ctrl-C at the sanity questions ends only that step, not the session
	if ! bash "$ROOT/lib/sanity/main.sh" --session "$PROFILE"; then
		why=$(grep 'SANITY: could not start' "$SD/status.log" 2>/dev/null | tail -n 1 | sed 's/.*could not start - //')
		echo; say "the sanity menu did not start${why:+: $why}"
		say "OpenOCD and GDB are still running - fix the cause and run '$ROOT/bringup.sh sanity', or close with Ctrl-b Q / $STOP_HINT"
		read -r -p "  press Enter to continue " _ || true
	fi
	trap - INT
else
	echo
	echo "  primary window : OpenOCD (top), GDB I-Class :$GDB_PORT_I | GDB C-Class :$GDB_PORT_C (bottom); UART0 (I-Class) / UART1 (C-Class) are the gtkterm windows"
	if [ "$MANUAL_UART" = 1 ]; then
		echo "  SAVE THE UART OUTPUT before you exit: in each gtkterm window, File > Save raw file (or Log > To file), save to"
		echo "      UART0 (I-Class) -> $RLOG/uart0.log"
		echo "      UART1 (C-Class) -> $RLOG/uart1.log"
		echo "  (that folder is on the FPGA PC; the exit copies both into $SD, writes SUMMARY.txt and clears that folder)"
	else
		echo "  UART output is logged automatically (gtkterm opens on the logging relays, port and baud preset);"
		echo "  the exit saves it as uart0.log (I-Class) and uart1.log (C-Class) in $SD"
	fi
	echo "  EXIT everything : Ctrl-b Q inside tmux,  or  Ctrl-b d and type  quit  here,  or  $STOP_HINT"
	echo
fi

# ---- 8. attach; a prompt takes over while detached ----
session_loop() {
	local cmd
	while :; do
		KEEP=0
		tmux attach -t "$SESSION" || true
		tmux has-session -t "$SESSION" 2>/dev/null || return 0         # ended: Ctrl-b Q, killed, or last pane exited
		KEEP=1; status "$SD" "SESSION: detached"
		say "detached - everything keeps running.  quit = stop all and save logs | attach | status | logs"
		while :; do
			read -e -r -p "bringup> " cmd || return 0                      # terminal closed: leave it running
			case $cmd in
				quit|q)
					if [ "$MANUAL_UART" = 1 ] && ! uart_saved "$RLOG"; then
						read -r -p "  gtkterm UART log(s) not saved yet in $RLOG. Stop anyway? [y/N] " cmd
						[[ $cmd =~ ^[Yy] ]] || continue
					fi
					KEEP=0; return 0 ;;
				attach|a|"") break ;;
				status) tail -n 15 "$SD/status.log" ;;
				logs)   echo "  $SD   (UART saves on the FPGA PC: $RLOG)" ;;
				*)      echo "  quit | attach | status | logs" ;;
			esac
		done
	done
}
session_loop
if [ "$KEEP" = 1 ]; then exit 0; fi         # terminal closed while detached: leave everything running

wait_stop_done                              # the Ctrl-b Q hotkey may still be finishing
if [ -e "$STATE" ]; then do_stop            # ended another way (quit, killed session): full exit now
elif [ -f "$SD/SUMMARY.txt" ]; then echo; say "session folder: $SD"; sed 's/^/    /' "$SD/SUMMARY.txt"
fi
