#!/usr/bin/env bash
# fpga.sh - FPGA emulation.
#   Primary terminal (tmux, one window "status"): OpenOCD on top, GDB cpu0 | GDB cpu1 below.
#   Two separate gtkterm GUI windows (UART0, UART1): you pick port and baud in each window yourself.
#   fpga.sh           asks log folder, IP and password, checks paths, opens everything  (normally started by bringup.sh)
#   fpga.sh --check   login + path check only
#   fpga.sh stop      full exit: collect logs, close gtkterm, OpenOCD, GDB, tmux and the ssh connection
# Exit while running: Ctrl-b Q inside tmux, or Ctrl-b d and then type quit.
# The log folder, the IP and the password are asked every run, unless the chosen profile has a credentials file
# (.config/credentials/<profile>.env in this folder, mode 600, git-ignored - see profiles.sh).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
load_conf

SELF=$(readlink -f "$0")
. "$HERE/fpga_common.sh"

pane_cmd()  {  # command line that opens an interactive shell on the FPGA PC using rc file $1
	local rc="bash --rcfile $RDIR/$1.rc -i"
	if [ -n "$FPGA_HOST" ]; then echo "ssh ${SSH_OPTS[*]} -X -t $FPGA_HOST $rc"; else echo "$rc"; fi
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
		for f in status.log openocd.log gdb_cpu0.log gdb_cpu1.log gdb_cpu0_clean.log gdb_cpu1_clean.log uart0.log uart1.log $([ -d "$SD/sanity" ] && echo sanity/report.txt); do
			if [ -s "$SD/$f" ]; then printf '  %-20s %s bytes%s\n' "$f" "$(stat -c %s "$SD/$f")" "$([ "$f" = uart1.log ] && [ -f "$SD/.single_uart" ] && echo '  (same UART as uart0.log - single-UART bitstream)')"
			else printf '  %-20s MISSING\n' "$f"; fi
		done
		for n in uart0 uart1; do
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
	: > "$STOPPING"                                                          # tells a running sanity.sh not to reopen gtkterm
	SD=$(cat "$STATE" 2>/dev/null); RLOG=$(cat "$RSTATE" 2>/dev/null)
	if [ -d "$SD" ] && [ -f "$SD/.test_running" ]; then                     # 0. a sanity test is running: let it judge and save first
		: > "$SD/.stop_req"; say "a sanity test is running - waiting for its verdict and UART log (up to 30 s) ..."
		for _ in $(seq 30); do [ -f "$SD/.judged" ] && break; sleep 1; done
		[ -f "$SD/.judged" ] && say "verdict recorded in sanity/report.txt" || say "no verdict after 30 s - saving the raw UART capture instead"
	fi
	[ -d "$SD" ] && [ -n "$RLOG" ] && collect_logs "$SD" "$RLOG"           # 1. logs first, while gtkterm and ssh are still alive
	target_sh "for f in $RDIR/gt_*.pid $RDIR/cap_*.pid $RDIR/relay_*.pid; do [ -f \"\$f\" ] && kill \$(cat \"\$f\") 2>/dev/null; rm -f \"\$f\"; done; true" 2>/dev/null   # 2. gtkterm windows + sanity captures of this tool
	case $RLOG in "$REMOTE_LOGS"/?*) target_sh "rm -rf '$RLOG'" 2>/dev/null ;; esac   # 2b. nothing of this run stays on the FPGA PC
	[ -d "$SD" ] && rm -f "$SD/.ready" "$SD/.stop_req" "$SD/.judged" "$SD/.test_running"   # not needed after the run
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
CHECK_ONLY=0; SANITY_MODE=0
case "${1:-}" in --check) CHECK_ONLY=1 ;; --sanity) SANITY_MODE=1 ;; esac
tmux has-session -t "$SESSION" 2>/dev/null && die "session '$SESSION' already running: tmux attach -t $SESSION   (or: $0 stop)"
command -v tmux >/dev/null || die "tmux not found: sudo apt install tmux"
rm -f "$STATE" "$RSTATE" "$PANES" "$STOPPING"      # leftovers of a crashed run must not be mistaken for this one

# ---- 1. profile (log folder, UART ports), IP, password (IP and password every run) ----
echo
# shellcheck source=profiles.sh
. "$HERE/profiles.sh"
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
ask_login_pw() {
	PW=""
	while [ -z "$PW" ]; do
		read -r -s -p "  ssh login password for $FPGA_HOST: " PW || die "input closed"; echo
		[ -n "$PW" ] || echo "  the password cannot be empty"
	done
}
# login: from the profile's credentials file when there is one (see profiles.sh), else asked
FROM_CRED=0; CRED_SUDO_PW=""; PW=""; LOGIN_TYPED=0
CRED_F=""; [ "$CHECK_ONLY" = 0 ] && CRED_F=$(cred_file "$PROFILE")
if [ -n "$CRED_F" ] && cred_load "$CRED_F"; then
	FROM_CRED=1; FPGA_HOST=$CRED_HOST; PW=$CRED_PW
	say "login from the credentials file of profile $(basename "$PROFILE" .mc): ${FPGA_HOST:-this PC}"
	if [ -n "$FPGA_HOST" ] && [ -z "$PW" ]; then ask_login_pw; LOGIN_TYPED=1; fi
else
	read -r -p "  FPGA PC as user@ip (blank = this PC): " FPGA_HOST
	if [ -n "$FPGA_HOST" ] && [[ $FPGA_HOST != *@* ]]; then
		read -r -p "  user name on $FPGA_HOST: " u; FPGA_HOST=$u@$FPGA_HOST
	fi
	[ -n "$FPGA_HOST" ] && { ask_login_pw; LOGIN_TYPED=1; }   # remote: the ssh login password. Local (blank IP): no login.
fi

KEEP=0
trap '[ "$KEEP" = 1 ] || do_stop' EXIT

ssh_login() {  # opens the ssh master with $PW; the password goes to ssh through an askpass script, never on the command line
	local ask rc
	ask=$(mktemp); chmod 700 "$ask"
	printf '#!/bin/sh\necho "$BRINGUP_PW"\n' > "$ask"
	BRINGUP_PW="$PW" SSH_ASKPASS="$ask" SSH_ASKPASS_REQUIRE=force ssh -X -M -fN -o NumberOfPasswordPrompts=1 "${SSH_OPTS[@]}" "$FPGA_HOST"; rc=$?
	rm -f "$ask"; return $rc
}
rm -f "$SOCK"
if [ -n "$FPGA_HOST" ]; then
	if ! ssh_login; then
		[ "$FROM_CRED" = 1 ] && [ "$LOGIN_TYPED" = 0 ] || die "ssh login failed"
		echo "  ssh login with the stored password failed (changed password?) - type it once more"
		ask_login_pw; LOGIN_TYPED=1
		ssh_login || die "ssh login failed - fix or delete $CRED_F"
	fi
	say "ssh connection up (reused by every pane and window, no more password prompts)"
fi

# ---- sudo: asked only when the FPGA PC really needs a password, verified before anything starts ----
HAVE_ASKPASS=0; SUDO_STATE=""; SUDO_PW_USED=""; SUDO_TYPED=0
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
	if [ "$FROM_CRED" = 1 ]; then                           # stored: no questions while the stored values work
		for spw in "$CRED_SUDO_PW" "$PW"; do
			[ -n "$spw" ] || continue
			if sudo_ok "$spw"; then install_askpass "$spw"; SUDO_PW_USED=$spw; SUDO_STATE="password verified (credentials file)"; return 0; fi
		done
		[ -n "$CRED_SUDO_PW$PW" ] && echo "  sudo did not accept the stored password"
	elif [ -n "$PW" ]; then
		read -r -p "  sudo needs a password. Same as the login password? [Y/n] " a || die "input closed"
		if [[ ! $a =~ ^[Nn] ]]; then
			if sudo_ok "$PW"; then install_askpass "$PW"; SUDO_PW_USED=$PW; SUDO_STATE="password verified"; return 0; fi
			echo "  sudo did not accept the login password"
		fi
	else
		say "sudo needs a password on this PC"
	fi
	while [ "$tries" -lt 3 ]; do
		read -r -s -p "  sudo password for $who: " spw || die "input closed"; echo
		[ -n "$spw" ] || { echo "  the password cannot be empty"; continue; }
		tries=$((tries + 1))
		if sudo_ok "$spw"; then install_askpass "$spw"; SUDO_PW_USED=$spw; SUDO_TYPED=1; SUDO_STATE="password verified"; return 0; fi
		echo "  sudo did not accept that password ($tries/3)"
	done
	die "sudo did not accept the password - nothing was started"
}
setup_sudo
# offer to keep what was typed, so this profile logs in by itself next time (only after the login and sudo both worked)
if [ -n "$CRED_F" ] && { [ "$LOGIN_TYPED" = 1 ] || [ "$SUDO_TYPED" = 1 ] || [ "$FROM_CRED" = 0 ]; }; then
	read -r -p "  save this login for profile $(basename "$PROFILE" .mc) in $CRED_F (mode 600, git-ignored)? [y/N] " a || a=""
	if [[ $a =~ ^[Yy] ]]; then
		SP=$SUDO_PW_USED; [ "$SP" = "$PW" ] && SP=""      # SUDO_PW only when it differs from the login password
		cred_save "$CRED_F" "$FPGA_HOST" "$PW" "$SP" && say "saved - next time this profile logs in without asking" || say "could not write $CRED_F"
	fi
fi
unset PW spw SUDO_PW_USED CRED_PW CRED_SUDO_PW SP
# offer auto-start: next ./bringup.sh goes straight to this mode + profile (only when the login is saved, so nothing is asked)
if [ "$CHECK_ONLY" = 0 ] && [ "${BRINGUP_AUTO:-0}" = 0 ] && [ -f "$CRED_F" ]; then
	A_NEW="$([ "$SANITY_MODE" = 1 ] && echo 2 || echo 1):$(basename "$PROFILE" .mc)"
	if [ "$AUTO_START" != "$A_NEW" ]; then
		read -r -p "  next time start this ($([ "$SANITY_MODE" = 1 ] && echo sanity tests || echo debug session), profile $(basename "$PROFILE" .mc)) straight away, no questions? [y/N] " a || a=""
		if [[ $a =~ ^[Yy] ]]; then
			AUTO_START=$A_NEW; save_conf
			say "auto-start on - ./bringup.sh --menu shows the menu once, --auto-off turns it off"
		fi
	fi
fi

# ---- 2. find the tools on the FPGA PC (asks only for what it cannot resolve), then the PASS/FAIL table ----
resolve_paths fpga
check_group fpga 1 || exit 1
derive

# ---- GDB run mode (./bringup.sh --linux | --cclass | --both): files checked on the FPGA PC before anything starts ----
GDB_RUN=${BRINGUP_GDB_RUN:-}; [ "$SANITY_MODE" = 1 ] && GDB_RUN=""     # sanity mode drives GDB itself
case $GDB_RUN in ""|linux|cclass|both) ;; *) die "unknown GDB run mode '$GDB_RUN' (linux, cclass or both)" ;; esac
if [ -n "$GDB_RUN" ]; then
	RHOME=$(target_sh 'echo $HOME')
	rpath() { local p=$1; [[ $p == "~/"* ]] && p=$RHOME/${p#\~/}; printf '%s' "$p"; }   # ~ = home on the FPGA PC
	L_ELF=$(rpath "$LINUX_ELF"); L_IMG=$(rpath "$LINUX_IMAGE"); C_ELF=$(rpath "$CCLASS_ELF")
	need=(); [ "$GDB_RUN" != cclass ] && need+=("$L_ELF" "$L_IMG"); [ "$GDB_RUN" != linux ] && need+=("$C_ELF")
	for f in "${need[@]}"; do
		target_sh "[ -f '$f' ]" || die "GDB run mode $GDB_RUN: $f not found on the FPGA PC (set it with e<number> in the profile menu) - nothing was started"
	done
	[[ $LINUX_IMAGE_ADDR =~ ^0x[0-9a-fA-F]+$ ]] || die "LINUX_IMAGE_ADDR '$LINUX_IMAGE_ADDR' is not a hex address"
	say "GDB run mode: $GDB_RUN"
fi
[ "$CHECK_ONLY" = 1 ] && exit 0

# ---- 3. dated session folder here, matching log folder on the FPGA PC ----
SD=$(new_session "$FPGA_LOGS" fpga)
RLOG=$REMOTE_LOGS/$(basename "$SD")
echo "$RLOG" > "$RSTATE"
target_sh "mkdir -p '$RLOG'"
status "$SD" "SESSION: start ($([ -n "$FPGA_HOST" ] && echo remote || echo local)$([ "$SANITY_MODE" = 1 ] && echo ", sanity mode, profile $(basename "$PROFILE" .mc)"))"
status "$SD" "SUDO: $SUDO_STATE"
[ -n "$GDB_RUN" ] && status "$SD" "GDB RUN: $GDB_RUN$([ "$GDB_RUN" != cclass ] && echo " | I-Class: load $L_ELF, restore $L_IMG binary $LINUX_IMAGE_ADDR")$([ "$GDB_RUN" != linux ] && echo " | C-Class: load $C_ELF") | then continue"
say "logs: $SD"

# ---- 4. rc files on the FPGA PC (load ~/.bashrc aliases, make sudo use the askpass) ----
ENV_LINE=":"; has_val FPGA_ENV_SCRIPT && ENV_LINE="[ -f '$FPGA_ENV_SCRIPT' ] && . '$FPGA_ENV_SCRIPT'"
SUDO_RC=":"; ASKPASS_ENV=""; SUDO_A=""   # with a stored password sudo runs as 'sudo -A'; if sudo is passwordless plain sudo is used
if [ "$HAVE_ASKPASS" = 1 ]; then
	SUDO_RC="export SUDO_ASKPASS=$RDIR/askpass"$'\n''sudo() { command sudo -A "$@"; }'
	ASKPASS_ENV="SUDO_ASKPASS=$RDIR/askpass "; SUDO_A="-A"
fi
# stale OpenOCDs / relays / gtkterms (ours or anyone's) would hold the J-Link or answer on 3333 instead of ours
clean_fpga_pc || die "the J-Link or a debug port is still in use on the FPGA PC (see above) - nothing was started"
rm -f "$SD/.ocd_ok" "$SD/.ocd_fail"
mkrc() {  # mkrc <name> <commands>
	target_in "cat > $RDIR/$1.rc" <<EOF
[ -f ~/.bashrc ] && . ~/.bashrc
shopt -s expand_aliases
${SUDO_RC}
${ENV_LINE}
$2
EOF
}
wait_port='for i in $(seq 120); do ss -ltn | grep -q ":%s " && break; sleep 1; done'
gdb_cmd() {  # gdb_cmd <cpu number> <port>: GDB also writes its own clean transcript (commands + output) on the FPGA PC
	echo "'$FPGA_GDB_BIN' -ex 'set logging file $RLOG/gdb_cpu$1.log' -ex 'set logging overwrite off' -ex 'set logging enabled on' -ex 'set trace-commands on' -ex 'set remotetimeout unlimited' -ex 'target remote localhost:$2'"
}
MOUNT_CMD=""; has_val FPGA_MOUNT_CMD && MOUNT_CMD=$FPGA_MOUNT_CMD
mountpoint_of() { printf '%s' "$1" | sed -n 's/.*mount[^&;|]* \([^ &;|]*\)$/\1/p'; }   # last word of the mount command
mkrc setup "${MOUNT_CMD}
exit"
mkrc ocd   "cd '$FPGA_OPENOCD_DIR' && $FPGA_OPENOCD_CMD"
# GDB command files for the run modes. A command file stops at its first error, so a failed load never runs 'continue'.
# --both: I-Class load + restore first, then the C-Class load (one JTAG cable), then both continue together.
GX0=""; GX1=""
if [ -n "$GDB_RUN" ]; then
	target_sh "rm -f $RDIR/i_loaded $RDIR/c_loaded"
	wait_mark() { printf 'echo [bringup] waiting for %s (Ctrl-C to stop waiting)\\n\nshell while [ ! -e %s ]; do sleep 2; done\n' "$1" "$RDIR/$2"; }
	I_LOAD="echo [bringup] I-Class: load + restore - the restore takes a few minutes\\n
load $L_ELF
restore $L_IMG binary $LINUX_IMAGE_ADDR
echo [bringup] I-Class: load + restore done\\n"
	C_LOAD="echo [bringup] C-Class: load - this takes about 15 minutes\\n
load $C_ELF
echo [bringup] C-Class: load done\\n"
	case $GDB_RUN in
		linux)  target_in "cat > $RDIR/gdb0.cmds" <<<"$I_LOAD"$'\ncontinue'; GX0=$RDIR/gdb0.cmds ;;
		cclass) target_in "cat > $RDIR/gdb1.cmds" <<<"$C_LOAD"$'\ncontinue'; GX1=$RDIR/gdb1.cmds ;;
		both)
			target_in "cat > $RDIR/gdb0.cmds" <<<"$I_LOAD
shell touch $RDIR/i_loaded
$(wait_mark "the C-Class load on :3334" c_loaded)
continue"
			target_in "cat > $RDIR/gdb1.cmds" <<<"$(wait_mark "the I-Class load + restore on :3333" i_loaded)
$C_LOAD
shell touch $RDIR/c_loaded
continue"
			GX0=$RDIR/gdb0.cmds; GX1=$RDIR/gdb1.cmds ;;
	esac
fi
mkrc gdb0  "$(printf "$wait_port" 3333)
$(gdb_cmd 0 3333)${GX0:+ -x '$GX0'}"
mkrc gdb1  "$(printf "$wait_port" 3334)
$(gdb_cmd 1 3334)${GX1:+ -x '$GX1'}"

# ---- 5. mount shared tools (needs the sudo askpass, so run it before the panes) ----
if [ -n "$MOUNT_CMD" ]; then
	MP=$(mountpoint_of "$MOUNT_CMD")
	if [ -n "$MP" ] && target_sh "findmnt -rn '$MP' >/dev/null"; then
		say "$MP is already mounted - skipping the mount command"
	else
		say "running: $MOUNT_CMD"
		eval "$(pane_cmd setup)" || true
	fi
fi

# ---- 6. primary tmux window ----
OCD=$(tmux new-session -d -s "$SESSION" -n status -x 240 -y 60 -P -F '#{pane_id}' "$(pane_wrap "$SD" "$(pane_cmd ocd)")") || die "tmux failed to start"
tmux set-option -t "$SESSION" mouse on
tmux set-option -t "$SESSION" status-right-length 60
tmux set-option -t "$SESSION" status-right " Ctrl-b Q = stop all + save logs "
tmux bind-key -T prefix Q confirm-before -p "Stop EVERYTHING? Save the gtkterm logs first! (y/n)" "run-shell -b \"'$SELF' stop\""
G0=$(tmux split-window -v -l 70% -t "$OCD" -P -F '#{pane_id}' "$(pane_wrap "$SD" "$(pane_cmd gdb0)")")
G1=$(tmux split-window -h -t "$G0" -P -F '#{pane_id}' "$(pane_wrap "$SD" "$(pane_cmd gdb1)")")
tmux_look "$SESSION:status"
label "$OCD" "OpenOCD"          colour58 openocd  "$SD"
label "$G0"  "GDB I-Class :3333" colour17 gdb_cpu0 "$SD"
label "$G1"  "GDB C-Class :3334" colour22 gdb_cpu1 "$SD"
touch "$SD/.ready"   # panes start only now, so the logs miss nothing
printf 'OCD=%q\nG0=%q\nG1=%q\nHAVE_ASKPASS=%q\n' "$OCD" "$G0" "$G1" "$HAVE_ASKPASS" > "$PANES"   # read by sanity.sh

# ---- 7. the two gtkterm GUI windows: port + baud from .config/uart.env (else the profile) ----
# gtkterm opens the real serial device (it cannot stay on a socat relay pty), so the UART output is saved by hand from gtkterm.
MANUAL_UART=0
if [ "$SANITY_MODE" = 0 ]; then                       # sanity mode reads the ports itself
	uart_env_load
	P0=${U0_PORT:-$UART0}; P1=${U1_PORT:-$UART1}; B0=${U0_BAUD:-$BAUD}; B1=${U1_BAUD:-$BAUD}
	say "UART0 (I-Class) ${P0:-?} @ $B0, UART1 (C-Class) ${P1:-?} @ $B1  (edit $UART_ENV to change)"
	if gtkterm_conf "$GT_CRLF"; then say "gtkterm: CR LF auto $([ "$GT_CRLF" = 1 ] && echo on || echo off) (section [bringup] in the gtkterm config on the FPGA PC; details in status.log)"
	else say "gtkterm: could not write the gtkterm config on the FPGA PC - set CR LF auto by hand (Configuration menu); see status.log"; fi
	for n in 0 1; do                                  # a port that is not there is reported, and that window is set by hand
		pv=P$n; if [ -n "${!pv}" ] && ! target_sh "[ -e '${!pv}' ]"; then say "UART$n port ${!pv} not found on the FPGA PC - set it by hand in its gtkterm"; printf -v "$pv" '%s' ""; fi
	done
	MANUAL_UART=1
	SINGLE=0; { [ "${UART_MODE:-dual}" = single ] || { [ -n "$P0" ] && [ "$P0" = "$P1" ]; }; } && SINGLE=1
	if [ "$SINGLE" = 1 ]; then                        # one shared UART: one gtkterm (two windows cannot hold one port)
		: > "$SD/.single_uart"
		if [ -n "$P0" ]; then launch_gtkterm uart0 "$P0" "$B0"; else launch_gtkterm uart0; fi
		status "$SD" "UART: one shared UART ${P0:-set by hand} @ $B0 (I-Class + C-Class) - save the gtkterm output by hand"
	else
		for n in 0 1; do
			pv=P$n; bv=B$n
			if [ -n "${!pv}" ]; then launch_gtkterm uart$n "${!pv}" "${!bv}"; else launch_gtkterm uart$n; fi
		done
		status "$SD" "UART: gtkterm on UART0 (I-Class) ${P0:-set by hand} @ $B0, UART1 (C-Class) ${P1:-set by hand} @ $B1 - save the output by hand"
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
	v=$(ocd_verdict "$SD/openocd.log")
	case $v in FAIL:*) ocd_failed "${v#FAIL:}"; exit 0 ;; UP) break ;; esac
	sleep 2
  done
  [ "$v" = UP ] || { ocd_failed "GDB ports not up after 240 s - see openocd.log (sudo, JTAG cable or config?)"; exit 0; }
  sleep 3                                                     # settle: a crash right after "Listening" shows up here
  v=$(ocd_verdict "$SD/openocd.log")
  case $v in FAIL:*) ocd_failed "${v#FAIL:}"; exit 0 ;; esac
  target_sh "pgrep -f '$OCD_NAME -f' >/dev/null" || { ocd_failed "OpenOCD exited right after starting - see openocd.log"; exit 0; }
  status "$SD" "OPENOCD: GDB port 3333 up"; status "$SD" "OPENOCD: GDB port 3334 up"
  : > "$SD/.ocd_ok"
) >/dev/null 2>&1 &
disown

if [ "$SANITY_MODE" = 1 ]; then
	echo
	echo "  sanity mode: window 'sanity' = test menu + UART0 (I-Class) / UART1 (C-Class); window 'status' = OpenOCD + both GDBs"
	echo "  EXIT everything: x in the sanity menu (or Ctrl-b Q, or $0 stop)"
	echo
	trap : INT                                          # Ctrl-C at the sanity questions ends only that step, not the session
	if ! bash "$HERE/sanity.sh" --session "$PROFILE"; then
		why=$(grep 'SANITY: could not start' "$SD/status.log" 2>/dev/null | tail -n 1 | sed 's/.*could not start - //')
		echo; say "the sanity menu did not start${why:+: $why}"
		say "OpenOCD and both GDBs are still running - fix the cause and run ./sanity.sh, or close with Ctrl-b Q / $0 stop"
		read -r -p "  press Enter to continue " _ || true
	fi
	trap - INT
else
	echo
	echo "  primary window : OpenOCD (top), GDB I-Class :3333 | GDB C-Class :3334 (bottom); UART0 (I-Class) / UART1 (C-Class) are the two gtkterm windows"
	if [ "$MANUAL_UART" = 1 ]; then
		echo "  SAVE THE UART OUTPUT before you exit: in each gtkterm window, File > Save raw file (or Log > To file), save to"
		echo "      UART0 (I-Class) -> $RLOG/uart0.log"
		echo "      UART1 (C-Class) -> $RLOG/uart1.log"
		echo "  (that folder is on the FPGA PC; the exit copies both into $SD, writes SUMMARY.txt and clears that folder)"
	else
		echo "  UART output is logged automatically (gtkterm opens on the logging relays, port and baud preset);"
		echo "  the exit saves it as uart0.log (I-Class) and uart1.log (C-Class) in $SD"
	fi
	echo "  EXIT everything : Ctrl-b Q inside tmux,  or  Ctrl-b d and type  quit  here,  or  $0 stop"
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
