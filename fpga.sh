#!/usr/bin/env bash
# fpga.sh - FPGA emulation.
#   Primary terminal (tmux, one window "status"): OpenOCD on top, GDB cpu0 | GDB cpu1 below.
#   Two separate gtkterm GUI windows (UART0, UART1): you pick port and baud in each window yourself.
#   fpga.sh           asks log folder, IP and password, checks paths, opens everything  (normally started by bringup.sh)
#   fpga.sh --check   login + path check only
#   fpga.sh stop      full exit: collect logs, close gtkterm, OpenOCD, GDB, tmux and the ssh connection
# Exit while running: Ctrl-b Q inside tmux, or Ctrl-b d and then type quit.
# The log folder, the IP and the password are asked every run. The IP and password are never saved.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
load_conf

SELF=$(readlink -f "$0")
SESSION=fpga_bringup
SOCK=/tmp/bringup-fpga-$USER.sock       # ssh master socket
STATE=/tmp/bringup-fpga-$USER.state     # session folder of the current run (written by new_session)
RSTATE=/tmp/bringup-fpga-$USER.rlog     # log folder on the FPGA PC for the current run
LOCKF=/tmp/bringup-fpga-$USER.lock      # only one stop runs at a time
RDIR=/dev/shm/bringup-fpga              # on the FPGA PC: sudo askpass + rc files, RAM only, removed on exit
REMOTE_LOGS=/tmp/bringup-fpga-logs      # on the FPGA PC: gtkterm saves + GDB transcripts go here, copied back at exit
SSH_OPTS=(-o ControlPath="$SOCK" -o StrictHostKeyChecking=accept-new)
FPGA_HOST=""                            # asked below, blank = this PC

# ---- run something on the FPGA PC (over the ssh master, or here when no IP was given) ----
use_ssh()   { [ -n "$FPGA_HOST" ] || [ -S "$SOCK" ]; }     # a live socket also lets 'fpga.sh stop' reach the FPGA PC
ssh_host()  { echo "${FPGA_HOST:-bringup-target}"; }      # host name is ignored when the control socket is used
target_sh() { if use_ssh; then ssh "${SSH_OPTS[@]}" "$(ssh_host)" "$1" </dev/null; else bash -c "$1" </dev/null; fi; }
target_x()  { if use_ssh; then ssh "${SSH_OPTS[@]}" -X "$(ssh_host)" "$1" </dev/null; else bash -c "$1" </dev/null; fi; }   # with X forwarding
target_in() { if use_ssh; then ssh "${SSH_OPTS[@]}" "$(ssh_host)" "$1"; else bash -c "$1"; fi; }                         # reads stdin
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
	{
		for n in uart0 uart1; do
			echo "==== ${n^^} ===="
			if [ -s "$SD/$n.log" ]; then cat "$SD/$n.log"; else echo "(nothing saved)"; fi
			echo
		done
	} > "$SD/uart_all.log"
	{
		echo "Session : $SD"
		echo "Stopped : $(date '+%F %T')"
		echo
		for f in status.log openocd.log gdb_cpu0.log gdb_cpu1.log gdb_cpu0_clean.log gdb_cpu1_clean.log uart0.log uart1.log uart_all.log; do
			if [ -s "$SD/$f" ]; then printf '  %-20s %s bytes\n' "$f" "$(stat -c %s "$SD/$f")"; else printf '  %-20s MISSING\n' "$f"; fi
		done
		for n in uart0 uart1; do
			[ -s "$SD/$n.log" ] || { echo; echo "WARNING: $n.log not saved. In its gtkterm window use File > Save raw file and save to: $RLOG/$n.log"; }
		done
	} > "$SD/SUMMARY.txt"
}

uart_saved() {  # uart_saved <log-folder-on-FPGA-PC>: true when both gtkterm logs exist and are not empty
	target_sh "[ -s '$1/uart0.log' ] && [ -s '$1/uart1.log' ]"
}

# ---- the single full exit ----
stop_body() {
	local SD RLOG
	SD=$(cat "$STATE" 2>/dev/null); RLOG=$(cat "$RSTATE" 2>/dev/null)
	[ -d "$SD" ] && [ -n "$RLOG" ] && collect_logs "$SD" "$RLOG"           # 1. logs first, while gtkterm and ssh are still alive
	target_sh "for f in $RDIR/gt_*.pid; do [ -f \"\$f\" ] && kill \$(cat \"\$f\") 2>/dev/null; done; true" 2>/dev/null   # 2. gtkterm windows of this tool
	tmux unbind-key -T prefix Q 2>/dev/null
	tmux kill-session -t "$SESSION" 2>/dev/null && say "tmux session stopped (OpenOCD and both GDBs closed)"   # 3.
	[ -d "$SD" ] && status "$SD" "SESSION: stopped"
	if [ -S "$SOCK" ]; then                                                  # 4. password file on the FPGA PC, ssh connection
		target_sh "rm -rf $RDIR" 2>/dev/null
		ssh -o ControlPath="$SOCK" -O exit bringup-target 2>/dev/null
	fi
	rm -rf "$RDIR" "$STATE" "$RSTATE" 2>/dev/null
	if [ -d "$SD" ]; then echo; say "session folder: $SD"; sed 's/^/    /' "$SD/SUMMARY.txt" 2>/dev/null; fi
	return 0
}
do_stop()       { ( flock -n 9 || exit 0; stop_body ) 9>"$LOCKF"; }      # a second stop while one runs does nothing
wait_stop_done(){ ( flock -w 120 9 ) 9>"$LOCKF"; }                      # wait for a running stop (e.g. from the Ctrl-b Q hotkey)

[ "${1:-}" = stop ] && { do_stop; exit 0; }
CHECK_ONLY=0; [ "${1:-}" = --check ] && CHECK_ONLY=1
tmux has-session -t "$SESSION" 2>/dev/null && die "session '$SESSION' already running: tmux attach -t $SESSION   (or: $0 stop)"
command -v tmux >/dev/null || die "tmux not found: sudo apt install tmux"
rm -f "$STATE" "$RSTATE"      # leftovers of a crashed run must not be mistaken for this one

# ---- 1. log folder, IP, password (every run) ----
echo
ask_log_root
read -r -p "  FPGA PC as user@ip (blank = this PC): " FPGA_HOST
if [ -n "$FPGA_HOST" ] && [[ $FPGA_HOST != *@* ]]; then
	read -r -p "  user name on $FPGA_HOST: " u; FPGA_HOST=$u@$FPGA_HOST
fi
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
status "$SD" "SESSION: start ($([ -n "$FPGA_HOST" ] && echo remote || echo local))"
status "$SD" "SUDO: $SUDO_STATE"
say "logs: $SD"

# ---- 4. rc files on the FPGA PC (load ~/.bashrc aliases, make sudo use the askpass) ----
ENV_LINE=":"; has_val FPGA_ENV_SCRIPT && ENV_LINE="[ -f '$FPGA_ENV_SCRIPT' ] && . '$FPGA_ENV_SCRIPT'"
SUDO_RC=":"; ASKPASS_ENV=""; SUDO_A=""   # with a stored password sudo runs as 'sudo -A'; if sudo is passwordless plain sudo is used
if [ "$HAVE_ASKPASS" = 1 ]; then
	SUDO_RC="export SUDO_ASKPASS=$RDIR/askpass"$'\n''sudo() { command sudo -A "$@"; }'
	ASKPASS_ENV="SUDO_ASKPASS=$RDIR/askpass "; SUDO_A="-A"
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
wait_port='for i in $(seq 120); do ss -ltn | grep -q ":%s " && break; sleep 1; done'
gdb_cmd() {  # gdb_cmd <cpu number> <port>: GDB also writes its own clean transcript (commands + output) on the FPGA PC
	echo "'$FPGA_GDB_BIN' -ex 'set logging file $RLOG/gdb_cpu$1.log' -ex 'set logging overwrite off' -ex 'set logging enabled on' -ex 'set trace-commands on' -ex 'set remotetimeout unlimited' -ex 'target remote localhost:$2'"
}
MOUNT_CMD=""; has_val FPGA_MOUNT_CMD && MOUNT_CMD=$FPGA_MOUNT_CMD
mountpoint_of() { printf '%s' "$1" | sed -n 's/.*mount[^&;|]* \([^ &;|]*\)$/\1/p'; }   # last word of the mount command
mkrc setup "${MOUNT_CMD}
exit"
mkrc ocd   "cd '$FPGA_OPENOCD_DIR' && $FPGA_OPENOCD_CMD"
mkrc gdb0  "$(printf "$wait_port" 3333)
$(gdb_cmd 0 3333)"
mkrc gdb1  "$(printf "$wait_port" 3334)
$(gdb_cmd 1 3334)"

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
label "$G0"  "GDB cpu0 :3333"   colour17 gdb_cpu0 "$SD"
label "$G1"  "GDB cpu1 :3334"   colour22 gdb_cpu1 "$SD"
touch "$SD/.ready"   # panes start only now, so the logs miss nothing

# ---- 7. the two gtkterm GUI windows (port and baud are set by hand in each window) ----
launch_gtkterm() {  # launch_gtkterm <name>
	local cmd="echo \$\$ > $RDIR/gt_$1.pid; ${ASKPASS_ENV}exec sudo $SUDO_A -E gtkterm"
	if use_ssh; then ssh "${SSH_OPTS[@]}" -X "$(ssh_host)" "$cmd" > "$SD/gtkterm_$1.out" 2>&1 </dev/null &
	else bash -c "$cmd" > "$SD/gtkterm_$1.out" 2>&1 </dev/null &
	fi
	disown
	status "$SD" "GTKTERM: $1 window opened (set port/baud by hand)"
}
launch_gtkterm uart0
launch_gtkterm uart1

( for p in 3333 3334; do
	up=0
	for _ in $(seq 120); do
		target_sh "ss -ltn | grep -q ':$p '" && { status "$SD" "OPENOCD: GDB port $p up"; up=1; break; }
		sleep 2
	done
	if [ $up = 0 ]; then
		status "$SD" "OPENOCD: port $p not up after 240 s - see openocd.log (sudo, JTAG cable or config?)"
		tmux display-message -d 15000 -t "$SESSION" "OpenOCD did not start (port $p) - see the OpenOCD pane / openocd.log" 2>/dev/null
	fi
  done ) >/dev/null 2>&1 &
disown

echo
echo "  primary window : OpenOCD (top), GDB cpu0 | cpu1 (bottom); UART0 / UART1 are the two gtkterm windows"
echo "  SAVE THE UART OUTPUT before you exit: in each gtkterm window, File > Save raw file (or Log > To file), save to"
echo "      UART0 -> $RLOG/uart0.log"
echo "      UART1 -> $RLOG/uart1.log"
echo "  (that folder is on the FPGA PC; the exit copies both into $SD and builds uart_all.log + SUMMARY.txt)"
echo "  EXIT everything : Ctrl-b Q inside tmux,  or  Ctrl-b d and type  quit  here,  or  $0 stop"
echo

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
					if ! uart_saved "$RLOG"; then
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
