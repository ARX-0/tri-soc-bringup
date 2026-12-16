#!/usr/bin/env bash
# fpga_common.sh - constants and helpers for the running FPGA session, shared by fpga.sh and sanity.sh.
# Source it after lib.sh; it does nothing by itself.

SESSION=fpga_bringup
SOCK=${SOCK:-/tmp/bringup-fpga-$USER.sock}       # ssh master socket
STATE=${STATE:-/tmp/bringup-fpga-$USER.state}     # session folder of the current run (written by new_session)
RSTATE=${RSTATE:-/tmp/bringup-fpga-$USER.rlog}     # log folder on the FPGA PC for the current run
PANES=${PANES:-/tmp/bringup-fpga-$USER.panes}     # tmux pane ids of OpenOCD / GDB cpu0 / GDB cpu1 (for sanity.sh)
LOCKF=${LOCKF:-/tmp/bringup-fpga-$USER.lock}      # only one stop runs at a time
STOPPING=${STOPPING:-/tmp/bringup-fpga-$USER.stopping}   # exists while a full stop is running
RDIR=${RDIR:-/dev/shm/bringup-fpga}              # on the FPGA PC: sudo askpass + rc files + pid files, RAM only, removed on exit
REMOTE_LOGS=${REMOTE_LOGS:-/tmp/bringup-fpga-logs}      # on the FPGA PC: gtkterm saves, GDB transcripts and sanity captures
SSH_OPTS=(-o ControlPath="$SOCK" -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=6)   # keepalive: long stress runs over an idle link
FPGA_HOST=${FPGA_HOST:-}                # user@ip while fpga.sh is starting; empty afterwards (the live socket is used)

# ---- run something on the FPGA PC (over the ssh master, or here when no IP was given) ----
use_ssh()   { [ -n "$FPGA_HOST" ] || [ -S "$SOCK" ]; }     # a live socket also lets 'fpga.sh stop' and sanity.sh reach the FPGA PC
ssh_host()  { echo "${FPGA_HOST:-bringup-target}"; }      # host name is ignored when the control socket is used
rssh()      { [ -S "$SOCK" ] || return 255; ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$@"; }   # only over the open link; never asks for a password
target_sh() { if use_ssh; then rssh "$(ssh_host)" "$1" </dev/null; else bash -c "$1" </dev/null; fi; }
target_x()  { if use_ssh; then rssh -X "$(ssh_host)" "$1" </dev/null; else bash -c "$1" </dev/null; fi; }   # with X forwarding
target_in() { if use_ssh; then rssh "$(ssh_host)" "$1"; else bash -c "$1"; fi; }                         # reads stdin
target_bg() { if use_ssh; then rssh -X "$(ssh_host)" "$1" </dev/null & else bash -c "$1" </dev/null & fi; disown; }   # long-running, in the background

# ---- the two gtkterm GUI windows ----
# needs SD (session folder), ASKPASS_ENV and SUDO_A (set when a sudo password is stored)
# gtkterm 1.x drops any pseudo-terminal (it asks udev about the port and closes it when udev does not know it),
# so it always opens the real serial device.
# CR LF auto has no command-line switch: it comes from a [bringup] section (a copy of your [default] with crlfauto set),
# loaded with -c bringup. gtkterm 1.1 reads ~/.gtktermrc, 1.2+ reads ${XDG_CONFIG_HOME:-~/.config}/.gtktermrc
# (and moves the old file there only when the new one is missing), so the section goes into both.
# -c must come first: options apply left to right and -c resets port and speed, so -p / -s after it win.
# The script prints INFO lines for status.log.
GT_CONF=""
GTKTERM_RC_SCRIPT='
crlf=$1
old="$HOME/.gtktermrc"; new="${XDG_CONFIG_HOME:-$HOME/.config}/.gtktermrc"
echo "INFO gtkterm version: $(dpkg-query -W -f "\${Version}" gtkterm 2>/dev/null || echo unknown) ($(command -v gtkterm))"
DEF="[default]\nport\t= /dev/ttyS0\nspeed\t= 115200\nbits\t= 8\nstopbits\t= 1\nparity\t= none\nflow\t= none\nwait_delay\t= 0\nwait_char\t= -1\nrs485_rts_time_before_tx\t= 30\nrs485_rts_time_after_tx\t= 30\necho\t= False\ncrlfauto\t= False\ntimestamp\t= False\nfont\t= \"Monospace 12\"\n"
put() {  # put <file>: make sure [default] exists, then (re)write [bringup] = [default] + crlfauto
	local f=$1 body
	mkdir -p "$(dirname "$f")" || return 1
	if [ ! -f "$f" ] || ! grep -qx "\[default\]" "$f"; then printf "$DEF" >> "$f"; echo "INFO added [default] to $f"; fi
	body=$(awk "/^\\[/{d=(\$0==\"[default]\"); next} d" "$f" | grep -v "^crlfauto" | sed "/^[[:space:]]*\$/d")
	awk "/^\\[/{s=(\$0==\"[bringup]\")} !s" "$f" > "$f.tmp" || return 1
	printf "[bringup]\n%s\ncrlfauto\t= %s\n" "$body" "$crlf" >> "$f.tmp" && mv -f "$f.tmp" "$f" || return 1
	echo "INFO [bringup] crlfauto=$crlf written to $f"
}
ok=0
put "$old" && ok=1                       # gtkterm 1.1 (and the file 1.2 moves when the new one is missing)
[ -f "$new" ] && { put "$new" && ok=1; } # gtkterm 1.2+
[ $ok = 1 ]
'
gtkterm_conf() {  # gtkterm_conf <1|0>: writes the [bringup] sections, logs what it did, sets GT_CONF; 1 when it could not
	local v=False out rc; [ "$1" = 1 ] && v=True
	GT_CONF=""
	out=$(target_in "bash -s -- $v" <<<"$GTKTERM_RC_SCRIPT" 2>&1); rc=$?
	while IFS= read -r l; do [ -n "$l" ] && status "$SD" "GTKTERM: ${l#INFO }"; done <<<"$out"
	[ $rc = 0 ] || { status "$SD" "GTKTERM: writing the [bringup] section failed (rc $rc) - CR LF auto not set"; return 1; }
	GT_CONF="-c bringup"
}
launch_gtkterm() {  # launch_gtkterm <uart0|uart1> [device baud]: on the device (as the user if allowed, else via sudo); no device = set by hand
	local cmd run env
	env='env HOME="$HOME" XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"'   # under sudo: still your gtkterm config, not root's
	run="if [ -r '${2:-/nonexistent}' ] && [ -w '${2:-/nonexistent}' ]; then echo \"RUN as \$(id -un): gtkterm $GT_CONF -p ${2:-} -s ${3:-115200}\"; exec gtkterm $GT_CONF"
	run="$run -p '${2:-}' -s ${3:-115200}; else echo \"RUN via sudo (no rw on ${2:-}): gtkterm $GT_CONF -p ${2:-} -s ${3:-115200}\"; ${ASKPASS_ENV}exec sudo $SUDO_A -E $env gtkterm $GT_CONF -p '${2:-}' -s ${3:-115200}; fi"
	if [ -n "${2:-}" ]; then cmd="echo \$\$ > $RDIR/gt_$1.pid; $run"
	else cmd="echo \$\$ > $RDIR/gt_$1.pid; ${ASKPASS_ENV}exec sudo $SUDO_A -E $env gtkterm $GT_CONF"; fi
	if use_ssh; then rssh -X "$(ssh_host)" "$cmd" > "$SD/gtkterm_$1.out" 2>&1 </dev/null &
	else bash -c "$cmd" > "$SD/gtkterm_$1.out" 2>&1 </dev/null &
	fi
	disown
	if [ -n "${2:-}" ]; then status "$SD" "GTKTERM: $1 window opened on $2 @ $3 (command: gtkterm $GT_CONF -p $2 -s $3; its output: gtkterm_$1.out)"
	else status "$SD" "GTKTERM: $1 window opened (set port/baud by hand)"; fi
}

# ---- start-up cleanup: nothing from an earlier run (or anyone else) may hold the J-Link, the debug ports or the UARTs ----
# Kills every OpenOCD, every holder of the J-Link USB node, of the ports 3333/3334/4444/6666 and of /dev/ttyUSB*/ttyACM*.
# On a shared FPGA PC that includes colleagues' sessions - every kill is printed and logged. BRINGUP_NO_CLEAN=1 skips it.
# needs SD, ASKPASS_ENV and SUDO_A. Returns 1 (message printed) when something still holds the J-Link or a port.
CLEAN_SCRIPT='
self=$$; par=$PPID
devs=$(lsusb -d 1366: 2>/dev/null | awk "{printf \"/dev/bus/usb/%s/%s\n\", \$2, substr(\$4,1,3)}")
ttys=$(ls /dev/ttyUSB* /dev/ttyACM* 2>/dev/null)
pids="$(pgrep -f "(^|/)openocd[^/ ]*( |$)") $(pgrep -x hw_server) $(pgrep -x cs_server)"   # Vivado hw_server/cs_server hold the VCU118 USB-JTAG
for d in $devs $ttys; do pids="$pids $(fuser "$d" 2>/dev/null)"; done
for p in 3333 3334 4444 6666; do pids="$pids $(fuser -n tcp $p 2>/dev/null)"; done
pids=$(printf "%s\n" $pids | grep -E "^[0-9]+$" | sort -un | grep -vxE "$self|$par")
for p in $pids; do echo "KILL $p $(ps -o lstart=,tty=,args= -p "$p" 2>/dev/null | tr -s " " | cut -c1-160)"; done
if [ -n "$pids" ]; then
	kill $pids 2>/dev/null; sleep 2
	for p in $pids; do kill -0 "$p" 2>/dev/null && kill -9 "$p" 2>/dev/null; done; sleep 1
fi
busy=""
for d in $devs; do [ -n "$(fuser "$d" 2>/dev/null)" ] && busy="$busy J-Link($d)"; done
for p in 3333 3334 4444 6666; do [ -n "$(fuser -n tcp $p 2>/dev/null)" ] && busy="$busy tcp:$p"; done
[ -z "$devs" ] && echo "NOJLINK"
echo "BUSY$busy"
'
clean_fpga_pc() {
	local out line n=0
	if [ "${BRINGUP_NO_CLEAN:-0}" = 1 ]; then status "$SD" "CLEAN: skipped (BRINGUP_NO_CLEAN=1)"; return 0; fi
	say "cleanup on the FPGA PC: stopping every OpenOCD, Vivado hw_server/cs_server and anything holding the J-Link, ports 3333/3334/4444/6666 or the UARTs"
	out=$(printf '%s\n' "$CLEAN_SCRIPT" | target_in "${ASKPASS_ENV}sudo $SUDO_A bash -s" 2>&1)
	while IFS= read -r line; do
		case $line in
			KILL\ *) n=$((n + 1)); echo "    killed ${line#KILL }"; status "$SD" "CLEAN: killed ${line#KILL }" ;;
			NOJLINK) echo "    note: no SEGGER J-Link (USB 1366:) visible on the FPGA PC"; status "$SD" "CLEAN: no J-Link visible (lsusb -d 1366:)" ;;
		esac
	done <<<"$out"
	line=$(grep '^BUSY' <<<"$out" | tail -n 1)
	status "$SD" "CLEAN: $n process(es) stopped"
	say "cleanup: $n process(es) stopped"
	if [ -z "$line" ]; then echo "    cleanup could not run on the FPGA PC:"; sed 's/^/      /' <<<"$out" | tail -n 5; return 1; fi
	if [ "$line" != BUSY ]; then
		echo "    still held after the cleanup:${line#BUSY}"; status "$SD" "CLEAN: still held:${line#BUSY}"; return 1
	fi
	return 0
}

# ---- OpenOCD verdict from its own log: WAIT (still starting) | UP (both GDB ports, no fatal error) | FAIL:<reason> ----
OCD_FAIL_RX="LIBUSB_ERROR_BUSY|No J-Link device found|Could not identify target type|Unsupported DTM version|Error: unable to open|Address already in use|Examination failed|failed to halt|Unable to halt|not examined|in procedure 'script'"
ocd_verdict() {  # ocd_verdict <openocd.log>
	local f=$1 hit
	if hit=$(grep -m1 -oE "$OCD_FAIL_RX" "$f" 2>/dev/null); then
		case $hit in
			*LIBUSB_ERROR_BUSY*|*"No J-Link"*) echo "FAIL:J-Link held by another process or not found ($hit)" ;;
			*"failed to halt"*|*"Unable to halt"*|*"Examination failed"*|*"not examined"*)
				local cpu; cpu=$(grep -m1 -oE '\[riscv\.cpu[0-9]\] (Unable to halt|Fatal: Hart [0-9]+ failed to halt|Examination failed)' "$f" | grep -oE 'cpu[0-9]')
				echo "FAIL:${cpu:-a core} does not respond (${hit}) - reset or re-program the FPGA, then run again" ;;
			*) echo "FAIL:$hit (see openocd.log)" ;;
		esac
		return
	fi
	grep -q 'Listening on port 3333 for gdb' "$f" 2>/dev/null && grep -q 'Listening on port 3334 for gdb' "$f" 2>/dev/null && { echo UP; return; }
	echo WAIT
}

close_gtkterm() {  # closes the windows this tool opened (pid files, as 'fpga.sh stop'); prints how many are still alive
	target_sh "for f in $RDIR/gt_*.pid; do [ -f \"\$f\" ] && kill \$(cat \"\$f\") 2>/dev/null; done; sleep 2; n=0; for f in $RDIR/gt_*.pid; do [ -f \"\$f\" ] && if kill -0 \$(cat \"\$f\") 2>/dev/null; then n=\$((n + 1)); else rm -f \"\$f\"; fi; done; echo \$n" 2>/dev/null
}
