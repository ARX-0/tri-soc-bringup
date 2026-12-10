#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck disable=SC2034  # library: its globals are used by the scripts that source it
#
# lib/fpga_common.sh - state of the running FPGA session and helpers shared by lib/fpga.sh,
# lib/sanity/*.sh and lib/evidence.sh. Source it after lib/common.sh; it does nothing by itself.
#
# Provides
#   target_sh / target_x / target_in / target_bg   run a command on the FPGA PC (or here, with no IP)
#   pidfile_kill_sh                               shell snippet that stops processes from pid files
#   launch_gtkterm / start_relay / close_gtkterm  the UART terminals of the debug session
#   clean_fpga_pc                                 start-up cleanup (lists, asks, then stops)
#   ocd_verdict / CORE_PORTS / single_cfg         OpenOCD start check and single-core config

SESSION=fpga_bringup                                         # tmux session name
# State files on this PC (one set per user). See docs/internals.md for the full protocol.
SOCK=${SOCK:-/tmp/bringup-fpga-$USER.sock}                   # ssh master socket
STATE=${STATE:-/tmp/bringup-fpga-$USER.state}                # session folder of the current run (new_session)
RSTATE=${RSTATE:-/tmp/bringup-fpga-$USER.rlog}               # log folder on the FPGA PC for the current run
PANES=${PANES:-/tmp/bringup-fpga-$USER.panes}                # tmux pane ids (OpenOCD, GDB core 0, GDB core 1)
LOCKF=${LOCKF:-/tmp/bringup-fpga-$USER.lock}                 # only one stop runs at a time
STOPPING=${STOPPING:-/tmp/bringup-fpga-$USER.stopping}       # exists while a full stop is running
# On the FPGA PC
RDIR=${RDIR:-/dev/shm/bringup-fpga-$USER}                    # sudo askpass, rc files, pid files - RAM only, removed at exit
REMOTE_LOGS=${REMOTE_LOGS:-/tmp/bringup-fpga-logs}           # gtkterm saves, GDB transcripts, sanity captures
# keepalive: long stress runs over an otherwise idle link. accept-new: first login to a new FPGA PC trusts its host key.
SSH_OPTS=(-o ControlPath="$SOCK" -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=6)
FPGA_HOST=${FPGA_HOST:-}                                     # user@ip while fpga.sh starts; later the live socket is used
FORCE_REMOTE=${FORCE_REMOTE:-0}                              # 1 = never fall back to running things on this PC

# ---------------------------------------------------------------------------
# Run something on the FPGA PC (over the ssh master), or here when no IP was given
# ---------------------------------------------------------------------------
use_ssh()   { [ "$FORCE_REMOTE" = 1 ] || [ -n "$FPGA_HOST" ] || [ -S "$SOCK" ]; }
ssh_host()  { echo "${FPGA_HOST:-bringup-target}"; }          # ignored when the control socket is used
rssh()      { [ -S "$SOCK" ] || return 255; ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$@"; }   # never asks for a password
target_sh() { if use_ssh; then rssh "$(ssh_host)" "$1" </dev/null; else bash -c "$1" </dev/null; fi; }
target_x()  { if use_ssh; then rssh -X "$(ssh_host)" "$1" </dev/null; else bash -c "$1" </dev/null; fi; }   # with X forwarding
target_in() { if use_ssh; then rssh "$(ssh_host)" "$1"; else bash -c "$1"; fi; }                         # reads stdin
target_bg() { if use_ssh; then rssh -X "$(ssh_host)" "$1" </dev/null & else bash -c "$1" </dev/null & fi; disown; }   # background

# pidfile_kill_sh <glob...>: a shell snippet (run it with target_sh) that kills the process in each pid file and removes the file
pidfile_kill_sh() {
	local g globs=""
	for g in "$@"; do globs+=" $RDIR/$g"; done
	# shellcheck disable=SC2016  # the snippet runs on the FPGA PC
	printf 'for f in%s; do [ -f "$f" ] && kill $(cat "$f") 2>/dev/null; rm -f "$f"; done; true' "$globs"
}

# ---------------------------------------------------------------------------
# UART terminals (debug mode). Need SD (session folder), ASKPASS_ENV and SUDO_A.
# ---------------------------------------------------------------------------
launch_gtkterm() {  # launch_gtkterm <uart0|uart1> [pty baud]: with a pty it opens on the logging relay, preset
	local cmd
	if [ -n "${2:-}" ]; then cmd="echo \$\$ > $RDIR/gt_$1.pid; exec gtkterm -p $2 -s $3"
	else cmd="echo \$\$ > $RDIR/gt_$1.pid; ${ASKPASS_ENV}exec sudo $SUDO_A -E gtkterm"; fi
	if use_ssh; then rssh -X "$(ssh_host)" "$cmd" > "$SD/gtkterm_$1.out" 2>&1 </dev/null &
	else bash -c "$cmd" > "$SD/gtkterm_$1.out" 2>&1 </dev/null &
	fi
	disown
	if [ -n "${2:-}" ]; then status "$SD" "GTKTERM: $1 window opened on the relay $2 @ $3 (logged automatically)"
	else status "$SD" "GTKTERM: $1 window opened (set port/baud by hand)"; fi
}

# start_relay <uart0|uart1> <device> <baud> <log folder on the FPGA PC>:
# serial port <-> pty, and everything the board prints also goes into <folder>/uartN.log
start_relay() {
	target_bg "echo \$\$ > $RDIR/relay_$1.pid; ${ASKPASS_ENV}exec sudo $SUDO_A socat -r '$4/$1.log' $2,b$3,raw,echo=0 PTY,link='$4/$1.pty',raw,echo=0,mode=666 2>> '$4/$1.relay.err'"
}

close_gtkterm() {  # closes the windows this tool opened; prints how many are still alive
	target_sh "for f in $RDIR/gt_*.pid; do [ -f \"\$f\" ] && kill \$(cat \"\$f\") 2>/dev/null; done; sleep 2; n=0; for f in $RDIR/gt_*.pid; do [ -f \"\$f\" ] && if kill -0 \$(cat \"\$f\") 2>/dev/null; then n=\$((n + 1)); else rm -f \"\$f\"; fi; done; echo \$n" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Start-up cleanup: nothing from an earlier run (or anyone else) may hold the JTAG adapter,
# the debug ports or the UARTs. Runs as root on the FPGA PC in two passes:
#   list  - who holds what (printed, nothing stopped)
#   kill  - stop them (only after you said yes, or with BRINGUP_YES=1 / --yes)
# Candidates: every OpenOCD, holders of a SEGGER J-Link (USB 1366:), OpenOCDs holding an FTDI adapter (0403:),
# holders of the GDB/telnet/TCL ports and of /dev/ttyUSB* /dev/ttyACM*. A non-OpenOCD program holding the FTDI
# (Vivado hw_server) is never stopped, only reported. BRINGUP_NO_CLEAN=1 skips the cleanup entirely.
# Output lines: CAND <pid> <user> <start> <tty> <command> | HOLD FTDI <id>|<who> | NOJTAG | BUSY[ list]
# ---------------------------------------------------------------------------
# shellcheck disable=SC2016  # runs as a script on the FPGA PC
CLEAN_SCRIPT='
mode=$1; ports="$2"
self=$$; par=$PPID
usbnodes() { lsusb -d "$1" 2>/dev/null | awk "{printf \"/dev/bus/usb/%s/%s\n\", \$2, substr(\$4,1,3)}"; }
devs=$(usbnodes 1366:)
ftdi=$(usbnodes 0403:)
ttys=$(ls /dev/ttyUSB* /dev/ttyACM* 2>/dev/null)
pids="$(pgrep -f "(^|/)openocd[^/ ]*( |$)")"
for d in $devs $ttys; do pids="$pids $(fuser "$d" 2>/dev/null)"; done
for d in $ftdi; do for p in $(fuser "$d" 2>/dev/null); do ps -o comm= -p "$p" 2>/dev/null | grep -q "^openocd" && pids="$pids $p"; done; done
for p in $ports; do pids="$pids $(fuser -n tcp $p 2>/dev/null)"; done
pids=$(printf "%s\n" $pids | grep -E "^[0-9]+$" | sort -un | grep -vxE "$self|$par")
for p in $pids; do echo "CAND $p $(ps -o user=,lstart=,tty=,args= -p "$p" 2>/dev/null | tr -s " " | cut -c1-160)"; done
if [ "$mode" = kill ] && [ -n "$pids" ]; then
	kill $pids 2>/dev/null; sleep 2
	for p in $pids; do kill -0 "$p" 2>/dev/null && kill -9 "$p" 2>/dev/null; done; sleep 1
fi
busy=""
for d in $devs; do [ -n "$(fuser "$d" 2>/dev/null)" ] && busy="$busy J-Link($d)"; done
for d in $ftdi; do
	for p in $(fuser "$d" 2>/dev/null); do
		ps -o comm= -p "$p" 2>/dev/null | grep -q "^openocd" && [ "$mode" = list ] && continue
		echo "HOLD FTDI $(lsusb -s "${d#/dev/bus/usb/}" 2>/dev/null | awk "{print \$6}")|$(ps -o comm= -p "$p" 2>/dev/null) (pid $p, user $(ps -o user= -p "$p" 2>/dev/null))"
		busy="$busy FTDI($d)"
	done
done
for p in $ports; do [ -n "$(fuser -n tcp $p 2>/dev/null)" ] && busy="$busy tcp:$p"; done
[ -z "$devs$ftdi" ] && echo "NOJTAG"
echo "BUSY$busy"
'

clean_run() {  # clean_run <list|kill>: run CLEAN_SCRIPT as root on the FPGA PC, print its output
	printf '%s\n' "$CLEAN_SCRIPT" \
		| target_in "${ASKPASS_ENV}sudo $SUDO_A bash -s $1 '$GDB_PORT_I $GDB_PORT_C $OCD_TELNET_PORT $OCD_TCL_PORT'" 2>&1
}

clean_fpga_pc() {  # returns 1 (reason printed) when something still holds the JTAG adapter or a port; needs SD, ASKPASS_ENV, SUDO_A
	local out line n=0 cands=()
	if [ "${BRINGUP_NO_CLEAN:-0}" = 1 ]; then status "$SD" "CLEAN: skipped (BRINGUP_NO_CLEAN=1)"; return 0; fi
	out=$(clean_run list)
	mapfile -t cands < <(grep '^CAND ' <<<"$out")
	if [ "${#cands[@]}" -gt 0 ]; then
		say "start-up cleanup: these processes on the FPGA PC hold the JTAG adapter, a debug port or a UART:"
		printf '    %-8s %-12s %s\n' PID USER "STARTED / TTY / COMMAND"
		for line in "${cands[@]}"; do
			line=${line#CAND }
			printf '    %-8s %-12s %s\n' "${line%% *}" "$(cut -d' ' -f2 <<<"$line")" "$(cut -d' ' -f3- <<<"$line")"
		done
		echo "    (on a shared FPGA PC some of these may belong to colleagues)"
		if [ "${BRINGUP_YES:-0}" != 1 ]; then
			if [ ! -t 0 ] || ! ask_yn "stop them all now?" n; then
				status "$SD" "CLEAN: declined - ${#cands[@]} process(es) left running"
				echo "    nothing was stopped. Close them yourself, or run again with --yes (or BRINGUP_NO_CLEAN=1 to skip the check)."
				return 1
			fi
		fi
		out=$(clean_run kill)
	fi
	while IFS= read -r line; do
		case $line in
			CAND\ *) n=$((n + 1)); status "$SD" "CLEAN: stopped ${line#CAND }" ;;
			NOJTAG)  echo "    note: no JTAG adapter visible on the FPGA PC (no SEGGER J-Link 1366:, no FTDI 0403:) - check the USB cable and board power"
			         status "$SD" "CLEAN: no JTAG adapter visible (lsusb -d 1366: / 0403:)" ;;
			HOLD\ *) line=${line#HOLD }
			         echo "    the JTAG adapter (${line%%|*}) is held by: ${line#*|}"
			         echo "      -> close Vivado's Hardware Manager (or: pkill hw_server) on the FPGA PC, then run again"
			         status "$SD" "CLEAN: JTAG adapter held by ${line#*|} (not stopped by bringup)" ;;
		esac
	done <<<"$out"
	line=$(grep '^BUSY' <<<"$out" | tail -n 1)
	status "$SD" "CLEAN: $n process(es) stopped"
	[ "$n" -gt 0 ] && say "cleanup: $n process(es) stopped"
	if [ -z "$line" ]; then echo "    the cleanup could not run on the FPGA PC:"; tail -n 5 <<<"$out" | sed 's/^/      /'; return 1; fi
	if [ "$line" != BUSY ]; then
		echo "    still held after the cleanup:${line#BUSY}"; status "$SD" "CLEAN: still held:${line#BUSY}"; return 1
	fi
	return 0
}

# ---------------------------------------------------------------------------
# OpenOCD verdict from its own log: WAIT (still starting) | UP (GDB ports listen, no fatal error) | FAIL:<reason>
# ---------------------------------------------------------------------------
OCD_FAIL_RX="LIBUSB_ERROR_BUSY|No J-Link device found|unable to open ftdi|Could not identify target type|Unsupported DTM version|Error: unable to open|Address already in use|Examination failed|failed to halt|Unable to halt|not examined|in procedure 'script'"

ocd_verdict() {  # ocd_verdict <openocd.log> [GDB ports that must listen, default: both cores]
	local f=$1 hit p ports=${2:-$GDB_PORT_I $GDB_PORT_C} cpu
	if hit=$(grep -m1 -oE "$OCD_FAIL_RX" "$f" 2>/dev/null); then
		case $hit in
			*LIBUSB_ERROR_BUSY*) echo "FAIL:the JTAG adapter is held by another program (Vivado hw_server / Hardware Manager, or another OpenOCD) - close it and run again ($hit)" ;;
			*"No J-Link"*|*"unable to open ftdi"*) echo "FAIL:no JTAG adapter found - check the USB cable and board power ($hit)" ;;
			*"failed to halt"*|*"Unable to halt"*|*"Examination failed"*|*"not examined"*)
				cpu=$(grep -m1 -oE '\[riscv\.cpu[0-9]\] (Unable to halt|Fatal: Hart [0-9]+ failed to halt|Examination failed)' "$f" | grep -oE 'cpu[0-9]')
				echo "FAIL:${cpu:-a core} does not respond (${hit}) - reset or re-program the FPGA, then run again" ;;
			*) echo "FAIL:$hit (see openocd.log)" ;;
		esac
		return
	fi
	for p in $ports; do grep -q "Listening on port $p for gdb" "$f" 2>/dev/null || { echo WAIT; return; }; done
	echo UP
}

CORE_PORTS() { [ "${CORES:-both}" = c ] && echo "$GDB_PORT_C" || echo "$GDB_PORT_I $GDB_PORT_C"; }   # GDB ports this bitstream has

# ---------------------------------------------------------------------------
# Single-core (C-Class only) bitstreams: a one-target copy of the two-target OpenOCD config.
# single_cfg <coreid>  < two-target cfg  > one-target cfg
# Keeps the SECOND 'target create' (the C-Class, riscv.cpu1 / GDB :3334, with its own work area) and sets its
# -coreid; drops the first target's create line, every line naming it (whole word) and any 'target smp';
# forces gdb_port 3334. Exit 3 when the input does not have exactly two targets with different names.
# ---------------------------------------------------------------------------
single_cfg() {
	awk -v cid="$1" -v port="$GDB_PORT_C" '
	{ L[NR] = $0 }
	$1 == "target" && $2 == "create" { n++; if (n == 1) { first = NR; name1 = $3 } else if (n == 2) { keep = NR; name2 = $3 } }
	END {
		if (n != 2 || name1 == name2) exit 3
		print "# bringup: single-core copy (C-Class only, coreid " cid ", GDB :" port ") - the original config is not changed"
		print "gdb_port " port
		for (i = 1; i <= NR; i++) {
			s = L[i]
			if (s ~ /^[ \t]*gdb_port[ \t]/ || s ~ /^[ \t]*target[ \t]+smp[ \t]/ || i == first) continue
			if (i != keep) { m = split(s, w, /[ \t{}\[\];]+/); hit = 0; for (k = 1; k <= m; k++) if (w[k] == name1) hit = 1; if (hit) continue }
			if (i == keep) {
				if (s ~ /-coreid[ \t]+[0-9]+/) sub(/-coreid[ \t]+[0-9]+/, "-coreid " cid, s)
				else s = s " -coreid " cid
			}
			print s
		}
	}'
}
