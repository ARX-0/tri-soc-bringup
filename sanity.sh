#!/usr/bin/env bash
# sanity.sh - sanity tests for a freshly programmed bitstream (run once per programming, not on every reconnect).
#   Normal use: ./bringup.sh -> 2) FPGA sanity tests. fpga.sh then logs in, starts OpenOCD + both GDBs (no gtkterm) and
#   opens this tool's menu in the tmux window "sanity".
#   ./sanity.sh   also works inside an open FPGA debug session (closes its gtkterm windows; Exit closes the whole session).
# I-Class = GDB :3333 = UART0      C-Class = GDB :3334 = UART1      (the port check fixes the ttyUSB order once)
# Menu: numbers tick/untick, a = run all, r/Enter = run ticked, n = untick all, p = port check, u = UART AUTO search, x = EXIT.
# Start: UART setup 1) AUTO (every port x baud, readable text decides) 2) manual 3) as saved in the profile.
# During a test: s = stop this test, q = stop this run. Do not type in the GDB panes while tests run.
# The tests are described in sanity.tests (local, not in git); fixed settings live in a profile profiles/<name>.mc.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
# shellcheck source=fpga_common.sh
. "$HERE/fpga_common.sh"
# shellcheck source=profiles.sh
. "$HERE/profiles.sh"
derive() { :; }                                   # lib.sh's derived paths are not needed here
BIN_DIR=""; SIM_OUT=""; SDK_EXAMPLES=""; VCD=""; FPGA_OPENOCD_DIR=""; FPGA_OPENOCD_CMD=""; SIM_TOOLS_PATH=""   # save_conf reads these
TESTS_FILE=${SANITY_TESTS:-$HERE/sanity.tests}   # the launcher replaces this with the profile's TESTS file (SANITY_TESTS still wins)

# =============================================================================================
# SETTINGS YOU CAN EDIT
STRESS_MINUTES=10     # default answer to "minutes per stress test?" (asked at each run; 0 = until you stop it), including the
                      # ST_FIRST + ST_SECOND stop/restart steps below. Change this number to run longer/shorter.
# =============================================================================================
PACK_MARKER=""        # name of a folder inside the test pack, used to find the pack on the FPGA PC (set in sanity.tests)
RUN_SECS=$((STRESS_MINUTES * 60))   # derived from STRESS_MINUTES - do not edit
ST_FIRST=60           # stress: seconds the I-Class runs alone before it is stopped
ST_SECOND=60          # stress: seconds the C-Class runs alone before the I-Class is restarted
BATCH_TIMEOUT=30      # batch: longest wait for each binary
TOHOST_POLL=3         # tohost rule: how often the core is stopped to read its tohost word (seconds)
QUIET_SECS=5          # batch: a binary is done once its UART printed something and then nothing new for this long
EARLY_GRACE=3         # seconds to keep listening after all expected text was seen
BAUDS="9600 19200 57600 115200 230400 460800 921600"
SEQ_ORDER="1 0"       # single-UART mode: order the cores run in (1 = C-Class, 0 = I-Class); the tests file may change it
T_ID=(); T_TITLE=(); T_KIND=(); T_DIR=(); T_E0=(); T_E1=(); T_R0=(); T_R1=(); T_SECS=(); T_RA=()
# add_test <id> <title> <both|stress|batch> <folder> <I-Class ELF or folder> <C-Class ELF or folder> <rules UART0> <rules UART1> <seconds> [rules on both UARTs together]
add_test() { T_ID+=("$1"); T_TITLE+=("$2"); T_KIND+=("$3"); T_DIR+=("$4"); T_E0+=("$5"); T_E1+=("$6"); T_R0+=("$7"); T_R1+=("$8"); T_SECS+=("$9"); T_RA+=("${10:-}"); }
cname() { [ "$1" = 0 ] && echo I-Class || echo C-Class; }

# =============================================================================================
# rules: "has:REGEX" (at least once)  "none:REGEX" (never)  "count=N:REGEX" (exactly N)  "min=N:REGEX" (at least N)
#        "tohost=N" (riscv-tests style: GDB reads the tohost word)   - joined with ;  - REGEX matched per line (grep -E)
# =============================================================================================
judge() {  # judge <rules> <slice-file> [pos]  -> 0 when every rule holds (pos = only has/min rules); JMSG says what failed
	local rules=$1 f=$2 only=${3:-} r head rx kind n c ok bad=0 RS
	JMSG=""
	IFS=';' read -ra RS <<<"$rules"
	for r in "${RS[@]}"; do
		[ -n "$r" ] || continue
		head=${r%%:*}; rx=${r#*:}; kind=${head%%=*}; n=${head#*=}; [ "$n" = "$head" ] && n=""
		[ "$kind" = tohost ] && continue                        # read from memory, not UART text (see tohost_wait)
		[ "$only" = pos ] && [[ $kind == none || $kind == count ]] && continue
		c=$(grep -cE -- "$rx" "$f" 2>/dev/null); c=${c:-0}
		case $kind in
			has)   [ "$c" -ge 1 ] && ok=1 || ok=0 ;;
			none)  [ "$c" -eq 0 ] && ok=1 || ok=0 ;;
			count) [ "$c" -eq "${n:-1}" ] && ok=1 || ok=0 ;;
			min)   [ "$c" -ge "${n:-1}" ] && ok=1 || ok=0 ;;
			*)     ok=0; JMSG+="${JMSG:+; }unknown rule '$r'"; bad=1; continue ;;
		esac
		if [ $ok = 0 ]; then
			bad=1; JMSG+="${JMSG:+; }$r (found $c)"
			[ "$kind" = none ] && JMSG+=" e.g. '$(grep -m1 -E -- "$rx" "$f" | cut -c1-60)'"
		fi
	done
	return $bad
}
has_exact() { [[ $1 == *count=* || $2 == *count=* ]]; }   # an exact-count rule needs the whole window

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

load_tests() {
	[ -f "$TESTS_FILE" ] || die "tests file $TESTS_FILE not found (profile key TESTS, or copy sanity.tests.example to sanity.tests)"
	# shellcheck disable=SC1090
	. "$TESTS_FILE"
	[ "${#T_ID[@]}" -gt 0 ] || die "sanity.tests defines no tests (add_test ...)"
	[ -n "$PACK_MARKER" ] || die "sanity.tests must set PACK_MARKER (a folder name inside the test pack)"
}

resolve_pack() {  # SANITY_DIR from the profile, checked; searched and picked when missing or wrong
	local tries=0 keep=$SANITY_DIR k saved
	PATH_TABLE=("SANITY_DIR|Sanity test pack: the folder that holds '$PACK_MARKER'|dir:$PACK_MARKER|dir|sanity|0")
	CONF=$(mktemp); printf 'SANITY_DIR=%q\n' "$keep" > "$CONF"
	saved=$(for k in $PROFILE_KEYS; do [ "$k" = SANITY_DIR ] || printf '%s=%q\n' "$k" "${!k}"; done)
	load_conf                                                  # clears LOG_ROOT and friends ...
	eval "$saved"                                              # ... so the profile's other values are put back
	while :; do
		if [ -n "${SANITY_DIR:-}" ] && ! target_sh "[ -e '$SANITY_DIR/$PACK_MARKER' ]"; then
			echo "  '$SANITY_DIR' does not hold '$PACK_MARKER' - not the test pack"; SANITY_DIR=""
		fi
		[ -n "${SANITY_DIR:-}" ] && break
		tries=$((tries + 1)); [ "$tries" -le 3 ] || die "no valid test pack selected"
		resolve_paths sanity
	done
	rm -f "$CONF"
}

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
	[ -f "$STATE" ] && [ -f "$RSTATE" ] && [ -f "$PANES" ] || die "the FPGA session did not leave its state files - restart it"
	tmux list-windows -t "$SESSION" -F '#W' | grep -qx sanity && die "a sanity window is already open (tmux window 'sanity')"
	SD=$(cat "$STATE"); RLOG=$(cat "$RSTATE")
	[ -d "$SD" ] || die "session folder $SD is gone"
	# from here on a stop is also written to status.log, so the session folder says why sanity did not start
	die() { status "$SD" "SANITY: could not start - $*"; printf '\033[1;31m[bringup] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
	[ -n "${PROFILE:-}" ] || pick_profile
	profile_load "$PROFILE"
	TESTS_FILE=${SANITY_TESTS:-$HERE/${TESTS:-sanity.tests}}
	load_tests
	say "tests: ${TESTS_FILE##*/} (${#T_ID[@]} tests)$([ -n "${SANITY_TESTS:-}" ] && echo ' - from SANITY_TESTS')"

	say "waiting for OpenOCD (GDB ports 3333 and 3334) ..."
	wait_ports "$([ "$mode" = session ] && echo 90 || echo 3)" || die "$([ -f "$SD/.ocd_fail" ] && cat "$SD/.ocd_fail" || echo "OpenOCD is not listening on 3333/3334 - check the OpenOCD pane / openocd.log")"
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

	ENG=$(tmux new-window -t "$SESSION" -n sanity -P -F '#{pane_id}' "bash '$HERE/sanity.sh' _engine '$SD/sanity/run.env'") || die "could not open the sanity window"
	U0=$(tmux split-window -h -l 55% -t "$ENG" -P -F '#{pane_id}' "$(tail_cmd cap0)")
	U1=$(tmux split-window -v -t "$U0" -P -F '#{pane_id}' "$(tail_cmd cap1)")
	tmux_look "$SESSION:sanity"
	tmux set-option -p -t "$ENG" @name "SANITY TESTS   (s = stop test   q = stop run)"
	tmux set-option -p -t "$U0" @name "UART0 · I-Class · $UART0 @$BAUD (live)"
	tmux set-option -p -t "$U1" @name "UART1 · C-Class · $UART1 @$BAUD (live)"
	printf 'U0PANE=%q\nU1PANE=%q\nSTANDALONE=%q\n' "$U0" "$U1" "$([ "$mode" = standalone ] && echo 1 || echo 0)" >> "$SD/sanity/run.env"
	tmux select-pane -t "$ENG"
	tmux select-window -t "$SESSION:sanity"
	if [ "$mode" = standalone ]; then
		if [ -z "${TMUX:-}" ]; then tmux attach -t "$SESSION"; else tmux switch-client -t "$SESSION"; fi
	fi
}

# =============================================================================================
# ENGINE: runs inside the tmux pane  (sanity.sh _engine <run.env>)
# =============================================================================================
gdb_pane() { [ "$1" = 0 ] && echo "$G0" || echo "$G1"; }      # core number -> tmux pane id
gdb_send() { tmux send-keys -t "$1" -l -- "$2"; tmux send-keys -t "$1" Enter; }
gdb_idle() { tmux capture-pane -p -t "$1" 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -n 1 | grep -qE '^\(gdb\) *$'; }
gdb_wait() {  # gdb_wait <pane> <seconds>: until GDB shows its idle prompt again
	local i
	sleep 0.5
	for ((i = 0; i < $2 * 2; i++)); do gdb_idle "$1" && return 0; sleep 0.5; done
	return 1
}
gdb_asks() { tmux capture-pane -p -t "$1" 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -n 1 | grep -q '(y or n)'; }
gdb_halt() {  # stop a running core (Ctrl-C), no-op when GDB is already at its prompt
	gdb_idle "$1" && return 0
	gdb_asks "$1" && { gdb_send "$1" "n"; gdb_wait "$1" 15 && return 0; }
	tmux send-keys -t "$1" C-c
	gdb_wait "$1" 15 && return 0
	gdb_asks "$1" && { gdb_send "$1" "n"; gdb_wait "$1" 15 && return 0; }
	return 1
}
gdb_load() {  # gdb_load <pane> <elf on the FPGA PC>: file + load; fails when GDB reports an error
	local p=$1 elf=$2
	gdb_halt "$p" || return 1
	tmux send-keys -t "$p" C-l; sleep 0.3                    # clear the screen so only this command's output is checked
	gdb_send "$p" "file '$elf'"; gdb_wait "$p" 30 || return 1
	gdb_send "$p" "load";        gdb_wait "$p" 180 || return 1
	! tmux capture-pane -p -t "$p" | grep -qE 'Load failed|Cannot access memory|Memory access error|No such file|not in executable format|Remote communication error|Ignoring packet error|Remote connection closed|You can.t do that|while the target is running|^Error'
}
gdb_cont() { gdb_send "$1" "continue"; }

# capture files: cap0.cap reads the port picked as UART0, cap1.cap the other one. U0CAP/U1CAP say which file really holds
# UART0 (I-Class) / UART1 (C-Class) - the port check swaps them when the ports were picked the wrong way round.
U0CAP=cap0; U1CAP=cap1
capf() { if [ "$1" = uart0 ]; then echo "$U0CAP"; else echo "$U1CAP"; fi; }
fsize() {  # fsize <capture file name>: bytes so far; an ssh hiccup is retried, then counts as 0
	local n try
	for try in 1 2 3; do
		n=$(target_sh "stat -c %s '$RLOG/sanity/$1.cap' 2>/dev/null || echo 0" | tr -d '\r\n')
		[[ $n =~ ^[0-9]+$ ]] && { echo "$n"; return; }
		sleep 1
	done
	echo 0
}
ffrom() { target_sh "tail -c +$(( $2 + 1 )) '$RLOG/sanity/$1.cap' 2>/dev/null" | tr -d '\r\000'; }   # ffrom <file> <offset>
cap_size() { fsize "$(capf "$1")"; }            # cap_size <uart0|uart1>
cap_from() { ffrom "$(capf "$1")" "$2"; }       # cap_from <uart0|uart1> <byte offset>
elf_ok()   { target_sh "[ -f '$1' ]"; }

record() {  # record <name> <PASS|FAIL|ERROR|ABORTED|SKIPPED> <detail>
	printf '%-34s %-8s %s\n' "$1" "$2" "$3" | tee -a "$REPORT"
	status "$SD" "SANITY: $1 $2 $3"
	case $2 in PASS|SKIPPED|ABORTED) rm -f "$OUT/${1}_uart0.log" "$OUT/${1}_uart1.log" ;; esac   # UART text is kept only for FAIL / ERROR
	[ "$1" = portcheck ] && return 0                         # informational, not a test
	case $2 in PASS) N_PASS=$((N_PASS + 1)) ;; FAIL|ERROR) N_FAIL=$((N_FAIL + 1)) ;; *) N_OTHER=$((N_OTHER + 1)) ;; esac
}

# waitfor <seconds> [early-check function]: one second at a time; returns 0 = time up, 3 = early check passed, 2 = stopped by key
WLABEL=""; PROG_FN=""
waitfor() {  # waitfor <seconds, 0 = no limit> [early-done fn]: 0 done, 2 stopped (s/q/Ctrl-b Q/link lost), 3 early done
	local secs=$1 early=${2:-} t=0 k="" step=10
	[ "$secs" = 0 ] || [ "$secs" -gt 120 ] && step=60
	while [ "$secs" = 0 ] || [ "$t" -lt "$secs" ]; do
		if [ -t 0 ]; then k=""; read -r -s -n 1 -t 1 k || true; else sleep 1; k=""; fi
		t=$((t + 1))
		[ "$STOP_ALL" = 1 ] && return 2
		case $k in s|S) ABORT=1; return 2 ;; q|Q) STOP_ALL=1; ABORT=1; return 2 ;; esac
		[ -f "$SD/.stop_req" ] && { STOP_ALL=1; ABORT=1; STOP_HOW="Ctrl-b Q"; return 2; }
		[ $((t % 30)) = 0 ] && ! link_ok && { LINK_LOST=1; STOP_ALL=1; return 2; }
		[ $((t % step)) = 0 ] && printf '  [%s] %s%s\n' "$WLABEL" "$([ "$secs" = 0 ] && echo "$(fmt_dur "$t") (no limit)" || echo "${t}s of ${secs}s")" "$([ -n "$PROG_FN" ] && "$PROG_FN")"
		[ -n "${CKPT_FN:-}" ] && [ $((t % 300)) = 0 ] && "$CKPT_FN"
		if [ -n "$early" ] && [ $((t % 2)) = 0 ] && "$early"; then return 3; fi
	done
	return 0
}
fmt_dur() { local s=$1; [ "$s" -ge 3600 ] && printf '%dh%02dm' $((s / 3600)) $((s % 3600 / 60)) || printf '%dm%02ds' $((s / 60)) $((s % 60)); }

# early finish for a pair of cores: every has/min rule already satisfied and no exact-count rule
PD_O0=0; PD_O1=0; PD_R0=""; PD_R1=""; PD_E0=""; PD_E1=""
pair_done() {
	local any=0
	has_exact "$PD_R0" "$PD_R1" && return 1
	cap_from uart0 "$PD_O0" > "$OUT/.poll0"; cap_from uart1 "$PD_O1" > "$OUT/.poll1"
	[ -n "$PD_E0" ] && [ -n "$PD_R0" ] && { any=1; judge "$PD_R0" "$OUT/.poll0" pos || return 1; }
	[ -n "$PD_E1" ] && [ -n "$PD_R1" ] && { any=1; judge "$PD_R1" "$OUT/.poll1" pos || return 1; }
	[ $any = 1 ]
}

# batch: done once the running core's UART printed something and then nothing new for QUIET_SECS
QD_LAST=-1; QD_T=0
quiet_done() {
	local n now
	if [ -n "$PD_E0" ]; then n=$(( $(cap_size uart0) - PD_O0 )); else n=$(( $(cap_size uart1) - PD_O1 )); fi
	now=$(date +%s)
	[ "$n" -gt 0 ] || return 1
	if [ "$n" != "$QD_LAST" ]; then QD_LAST=$n; QD_T=$now; return 1; fi
	[ $(( now - QD_T )) -ge "$QUIET_SECS" ]
}

brief() {  # brief <slice> <elf>: short output as text ('PP'), longer output as a line count, '-' when that core did not run
	[ -n "$2" ] || { echo "-"; return; }
	local n; n=$(wc -c < "$1")
	if [ "$n" -le 40 ]; then printf "'%s'" "$(tr '\n' ' ' < "$1" | sed 's/ *$//')"; else echo "$(grep -c '' "$1") lines"; fi
}

finish_judge() {  # finish_judge <name> <o0> <o1> <e0> <e1> <r0> <r1> [rules on both]: halt, take the slices, judge, record
	local name=$1 o0=$2 o1=$3 e0=$4 e1=$5 r0=$6 r1=$7 ra=${8:-} f0=$OUT/${1}_uart0.log f1=$OUT/${1}_uart1.log msg="" bad=0
	gdb_halt "$G0"; gdb_halt "$G1"; sleep 1
	cap_from uart0 "$o0" > "$f0"; cap_from uart1 "$o1" > "$f1"
	if [ "$ABORT" = 1 ]; then record "$name" ABORTED "stopped from the keyboard (its UART text is in uart0_full.log / uart1_full.log)"; return; fi
	if [ -n "$e0" ] && ! judge "$r0" "$f0"; then bad=1; msg+="I-Class UART0: $JMSG  "; fi
	if [ -n "$e1" ] && ! judge "$r1" "$f1"; then bad=1; msg+="C-Class UART1: $JMSG  "; fi
	if [ -n "$ra" ]; then { cat "$f0"; echo; cat "$f1"; } > "$OUT/.both"; judge "$ra" "$OUT/.both" || { bad=1; msg+="BOTH UARTS: $JMSG  "; }; fi
	local c ok0="" ok1="" err=0
	[ -n "$e0" ] && ok0="I-Class $(brief "$f0" "$e0")"; [ -n "$e1" ] && ok1="C-Class $(brief "$f1" "$e1")"
	for c in 0 1; do
		[ -n "$(eval echo "\$TH_W$c")" ] || continue
		tohost_verdict "$c"
		[ "$TV_BAD" = 0 ] || { bad=1; msg+="$(cname "$c"): $TV_MSG  "; }
		[ "$TV_BAD" = 2 ] && err=1
		if [ "$c" = 0 ]; then ok0="I-Class $TV_MSG"; else ok1="C-Class $TV_MSG"; fi
	done
	if [ $err = 1 ]; then record "$name" ERROR "$msg$RETRY_NOTE${STOP_NOTE:-}"
	elif [ $bad = 1 ]; then record "$name" FAIL "$msg$RETRY_NOTE${STOP_NOTE:-}"
	else record "$name" PASS "$ok0${ok0:+${ok1:+  }}$ok1$RETRY_NOTE${STOP_NOTE:-}"; fi
	RETRY_NOTE=""; TH_W0=""; TH_W1=""; TH_V0=""; TH_V1=""
}

load_both() {  # load_both <name> <e0> <e1>: returns 1 (and records ERROR) when a load fails
	[ -n "$2" ] && { gdb_load "$G0" "$2" || { record "$1" ERROR "load failed on the I-Class: ${2##*/} (see GDB I-Class :3333)"; return 1; }; }
	[ -n "$3" ] && { gdb_load "$G1" "$3" || { record "$1" ERROR "load failed on the C-Class: ${3##*/} (see GDB C-Class :3334)"; return 1; }; }
	return 0
}

RETRY_NOTE=""
# ---- tohost rule: riscv-tests style binaries finish in write_tohost and leave their result in the tohost word ----
tohost_want() { grep -oE '(^|;)tohost=[0-9]+' <<<"$1" | head -n 1 | sed 's/.*=//'; }   # expected value from a rule string, or ''
tohost_read() {  # tohost_read <pane>: hex value, 'nosym' when the ELF has no tohost, '' when unreadable
	local out
	tmux send-keys -t "$1" C-l; sleep 0.3
	gdb_send "$1" "p/x *(unsigned long *)&tohost"; gdb_wait "$1" 10
	out=$(tmux capture-pane -p -t "$1")
	if grep -q 'No symbol' <<<"$out"; then echo nosym; return; fi
	grep -oE '\$[0-9]+ = 0x[0-9a-fA-F]+' <<<"$out" | tail -n 1 | sed 's/.*= //'
}
TH_W0=""; TH_W1=""; TH_V0=""; TH_V1=""
tohost_wait() {  # tohost_wait <seconds>: stop the tohost cores every TOHOST_POLL s and read tohost until written; 2 = stopped by key
	local secs=$1 t=0 c p v rc done_all
	while :; do
		waitfor "$TOHOST_POLL"; rc=$?; [ $rc = 2 ] && return 2
		t=$((t + TOHOST_POLL)); done_all=1
		for c in 0 1; do
			[ -n "$(eval echo "\$TH_W$c")" ] || continue
			p=$(gdb_pane "$c"); gdb_halt "$p"
			v=$(tohost_read "$p"); printf -v "TH_V$c" '%s' "$v"
			if [ -z "$v" ] || [ "$v" = nosym ] || [ $((v)) -ne 0 ]; then continue; fi
			done_all=0
			[ "$t" -lt "$secs" ] && gdb_cont "$p"
		done
		[ $done_all = 1 ] || [ "$t" -ge "$secs" ] && return 0
	done
}
tohost_verdict() {  # tohost_verdict <core>: sets TV_BAD (0/1/2=error) and TV_MSG
	local w v; w=$(eval echo "\$TH_W$1"); v=$(eval echo "\$TH_V$1")
	TV_BAD=0; TV_MSG="tohost=$v"
	if [ "$v" = nosym ]; then TV_BAD=2; TV_MSG="no tohost symbol in this ELF"
	elif [ -z "$v" ]; then TV_BAD=2; TV_MSG="could not read tohost (see the GDB pane)"
	elif [ $((v)) -eq 0 ]; then TV_BAD=1; TV_MSG="tohost never written (binary did not finish)"
	elif [ $((v)) -ne "$w" ]; then TV_BAD=1; TV_MSG="tohost=$v (test case $(( v >> 1 )) failed)"; fi
}

run_pair() {  # run_pair <name> <e0|''> <e1|''> <rules0> <rules1> <seconds> [retry]: both cores at once
	local name=$1 e0=$2 e1=$3 r0=$4 r1=$5 secs=$6 retry=${7:-0} o0 o1 rc s0 s1
	ABORT=0; RETRY_NOTE=""; [ "$retry" = 1 ] && RETRY_NOTE=" (after 1 retry)"
	load_both "$name" "$e0" "$e1" || { gdb_halt "$G0"; gdb_halt "$G1"; return; }
	o0=$(cap_size uart0); o1=$(cap_size uart1)
	PD_O0=$o0; PD_O1=$o1; PD_R0=$r0; PD_R1=$r1; PD_E0=$e0; PD_E1=$e1
	[ -n "$e0" ] && gdb_cont "$G0"; [ -n "$e1" ] && gdb_cont "$G1"
	QD_LAST=-1; QD_T=0; WLABEL=$name
	TH_W0=""; TH_W1=""; TH_V0=""; TH_V1=""
	[ -n "$e0" ] && TH_W0=$(tohost_want "$r0"); [ -n "$e1" ] && TH_W1=$(tohost_want "$r1")
	if [ -n "$TH_W0$TH_W1" ]; then tohost_wait "$secs"; rc=$?
	else waitfor "$secs" "${PAIR_EARLY:-pair_done}"; rc=$?; fi
	[ $rc = 3 ] && [ "${PAIR_EARLY:-pair_done}" = pair_done ] && sleep "$EARLY_GRACE"
	if [ "$retry" = 0 ] && [ "$ABORT" = 0 ] && [ "$STOP_ALL" = 0 ]; then   # a core that ran but printed nothing: try once more
		gdb_halt "$G0"; gdb_halt "$G1"; sleep 1
		s0=$(( $(cap_size uart0) - o0 )); s1=$(( $(cap_size uart1) - o1 ))
		if { [ -n "$e0" ] && [ -z "$TH_W0" ] && [ "$s0" -le 0 ]; } || { [ -n "$e1" ] && [ -z "$TH_W1" ] && [ "$s1" -le 0 ]; }; then
			say "$name: a core printed nothing - retrying once"
			status "$SD" "SANITY: $name no output on a UART - retrying once"
			run_pair "$name" "$e0" "$e1" "$r0" "$r1" "$secs" 1; return
		fi
	fi
	finish_judge "$name" "$o0" "$o1" "$e0" "$e1" "$r0" "$r1" "${PAIR_RA:-}"
}

rcount() {  # rcount <capture name> <offset> <regex>: matching lines after offset, counted on the FPGA PC
	local n; n=$(target_sh "tail -c +$(( $2 + 1 )) '$RLOG/sanity/$1.cap' 2>/dev/null | tr -d '\r' | grep -acE '$3'" | tr -dc 0-9); echo "${n:-0}"
}
stress_counts() {  # extra text for the progress line: P / F lines and size so far (one block with a shared UART)
	local el=$(( $(date +%s) - ST_T0 )) b
	b=$(( $(cap_size uart0) - ST_O0 ))
	if single_uart; then
		printf '   P:%s F:%s  %s KB  (s = stop and judge)' "$(rcount "$U0CAP" "$ST_O0" '^P$')" "$(rcount "$U0CAP" "$ST_O0" '^(F|FA:)')" "$(( b / 1024 ))"
	else
		printf '   UART0 P:%s F:%s   UART1 P:%s F:%s  (s = stop and judge)' "$(rcount "$U0CAP" "$ST_O0" '^P$')" "$(rcount "$U0CAP" "$ST_O0" '^(F|FA:)')" \
			"$(rcount "$U1CAP" "$ST_O1" '^P$')" "$(rcount "$U1CAP" "$ST_O1" '^(F|FA:)')"
	fi
	: "$el"
}
stress_ckpt() {  # every 5 min: copy the new part of the capture(s) to this PC and log the counts (survives a lost link)
	local u n
	for u in uart0 uart1; do
		[ "$u" = uart1 ] && single_uart && continue
		n=$(cap_size "$u"); local var=CK_${u}; local from=${!var:-$([ "$u" = uart0 ] && echo "$ST_O0" || echo "$ST_O1")}
		[ "$n" -gt "$from" ] && cap_from "$u" "$from" >> "$OUT/${WLABEL}_${u}_live.log" && printf -v "$var" '%s' "$n"
	done
	status "$SD" "STRESS: $WLABEL $(fmt_dur $(( $(date +%s) - ST_T0 )))$(stress_counts | sed 's/  (s = stop and judge)//')"
}

run_stress() {  # run_stress <name> <e0> <e1> <rules0> <rules1> <total seconds, 0 = until stopped> [rules on both]: core 0 alone, stop, core 1 alone, restart core 0, run on
	local name=$1 e0=$2 e1=$3 r0=$4 r1=$5 secs=$6 ra=${7:-} t0 o0 o1 left rc=0
	ABORT=0; LINK_LOST=0; STOP_HOW=""; t0=$(date +%s); WLABEL=$name
	load_both "$name" "$e0" "$e1" || { gdb_halt "$G0"; gdb_halt "$G1"; return; }
	o0=$(cap_size uart0); o1=$(cap_size uart1)
	ST_O0=$o0; ST_O1=$o1; ST_T0=$t0; ST_TOTAL=$secs; PROG_FN=stress_counts; CKPT_FN=stress_ckpt; CK_uart0=""; CK_uart1=""
	: > "$OUT/${name}_uart0_live.log"; single_uart || : > "$OUT/${name}_uart1_live.log"
	[ "$secs" = 0 ] && say "$name runs until you stop it: s = stop and judge this test, q = stop the run, Ctrl-b Q = stop everything (all judged and saved)"
	[ -n "$e0" ] && gdb_cont "$G0"
	waitfor "$ST_FIRST" || rc=$?
	if [ $rc != 2 ]; then
		gdb_halt "$G0"                                          # step 2 of the procedure: stop core 0 ...
		[ -n "$e1" ] && gdb_cont "$G1"                          # ... run core 1 ...
		waitfor "$ST_SECOND" || rc=$?
	fi
	if [ $rc != 2 ]; then
		[ -n "$e0" ] && gdb_cont "$G0"                          # ... restart core 0, core 1 keeps running
		if [ "$secs" = 0 ]; then waitfor 0 || true
		else left=$(( secs - ($(date +%s) - t0) )); [ "$left" -gt 0 ] || left=1; waitfor "$left" || true; fi
	fi
	link_ok && stress_ckpt
	PROG_FN=""; CKPT_FN=""
	if [ "$LINK_LOST" = 1 ]; then
		record "$name" ERROR "ssh link to the FPGA PC lost after $(fmt_dur $(( $(date +%s) - t0 ))) - text up to the last 5-min checkpoint in sanity/${name}_uart0_live.log"
		return
	fi
	# a stress test that you stop is judged on what it printed so far (never thrown away as ABORTED)
	[ "$ABORT" = 1 ] && STOP_NOTE=" - stopped by you (${STOP_HOW:-s/q}) after $(fmt_dur $(( $(date +%s) - t0 )))" || STOP_NOTE=" - ran $(fmt_dur $(( $(date +%s) - t0 )))"
	ABORT=0
	finish_judge "$name" "$o0" "$o1" "$e0" "$e1" "$r0" "$r1" "$ra"
	STOP_NOTE=""
}

run_batch() {  # run_batch <id> <base> <folder core0> <folder core1> <rules0> <rules1> <per-binary seconds>
	# every binary runs alone on its own core: core-0 folder on GDB 3333 (UART0 judged), then core-1 folder on GDB 3334 (UART1 judged)
	local id=$1 base=$2 d0=$3 d1=$4 r0=$5 r1=$6 secs=$7 c d list n any=0
	PAIR_EARLY=quiet_done
	for c in 0 1; do
		d=$d0; [ "$c" = 1 ] && d=$d1
		[ -n "$d" ] || continue
		list=$(target_sh "cd '$base/$d' 2>/dev/null && ls -1 *.shakti 2>/dev/null")
		[ -n "$list" ] || { record "$id" ERROR "no .shakti files in $base/$d"; continue; }
		any=1
		while IFS= read -r n; do
			[ -n "$n" ] || continue
			if [ "$STOP_ALL" = 1 ]; then record "${id}_${n%.shakti}" SKIPPED "run stopped"; continue; fi
			if [ "$c" = 0 ]; then run_pair "${id}_${n%.shakti}" "$base/$d/$n" "" "$r0" "" "$secs"
			else                 run_pair "${id}_${n%.shakti}" "" "$base/$d/$n" "" "$r1" "$secs"; fi
		done <<<"$list"
	done
	PAIR_EARLY=""
	[ $any = 1 ] || [ -n "$d0$d1" ] || record "$id" ERROR "no binary folders named in sanity.tests"
}

single_uart() { [ "${UART_MODE:-dual}" = single ] || [ "$UART0" = "$UART1" ]; }
run_seq() {  # run_seq <name> <e0> <e1> <rules0> <rules1> <seconds>: single UART - one core at a time, each judged on its own text
	local name=$1 e0=$2 e1=$3 r0=$4 r1=$5 secs=$6 c
	for c in $SEQ_ORDER; do
		[ "$STOP_ALL" = 1 ] && { record "$name-$(cname "$c")" SKIPPED "run stopped"; continue; }
		if [ "$c" = 1 ] && [ -n "$e1" ]; then
			say "$name: C-Class alone (single UART)"; run_pair "$name-C-Class" "" "$e1" "" "$r1" "$secs"
		elif [ "$c" = 0 ] && [ -n "$e0" ]; then
			say "$name: I-Class alone (single UART)"; run_pair "$name-I-Class" "$e0" "" "$r0" "" "$secs"
		fi
	done
}

run_test() {  # run_test <index in the T_ arrays>
	local i=$1 id=${T_ID[i]} base e0="" e1="" p
	CUR_TEST=$id
	base="$SANITY_DIR/${T_DIR[i]}"
	echo; say "=== $id - ${T_TITLE[i]} ==="
	if [ "${T_KIND[i]}" = batch ]; then run_batch "$id" "$SANITY_DIR/${T_DIR[i]}" "${T_E0[i]}" "${T_E1[i]}" "${T_R0[i]}" "${T_R1[i]}" "${T_SECS[i]}"; return; fi
	[ -n "${T_E0[i]}" ] && e0="$base/${T_E0[i]}"
	[ -n "${T_E1[i]}" ] && e1="$base/${T_E1[i]}"
	if [ -z "$e0$e1" ]; then record "$id" SKIPPED "no ELF named in sanity.tests"; return; fi
	for p in "$e0" "$e1"; do
		[ -z "$p" ] || elf_ok "$p" || { record "$id" ERROR "ELF not found on the FPGA PC: $p"; return; }
	done
	case ${T_KIND[i]} in
		both)   if single_uart; then
		            [ -n "${T_RA[i]}" ] && say "$id: rules on both UARTs together are skipped in single-UART mode"
		            run_seq "$id" "$e0" "$e1" "${T_R0[i]}" "${T_R1[i]}" "${T_SECS[i]}"
		        else PAIR_RA=${T_RA[i]}; run_pair "$id" "$e0" "$e1" "${T_R0[i]}" "${T_R1[i]}" "${T_SECS[i]}"; PAIR_RA=""; fi ;;
		stress) single_uart && echo "  note: single UART - the stress rules count lines from both cores" >> "$REPORT"
		        run_stress "$id" "$e0" "$e1" "${T_R0[i]}" "${T_R1[i]}" "${STRESS_RUN_SECS:-${T_SECS[i]}}" "${T_RA[i]}" ;;
		*)      record "$id" ERROR "unknown test kind '${T_KIND[i]}' (both | stress | batch)" ;;
	esac
}

link_ok() { [ "${REMOTE:-0}" = 0 ] || [ -S "$SOCK" ]; }   # a remote run never falls back to running things on this PC

PC_T0="Port check: Hello World , Hart Id = 0"; PC_T1="Port check: Hello World , Hart Id = 1"
make_portcheck_files() {  # portcheck0.gdb / portcheck1.gdb on the FPGA PC: write the text byte by byte into each UART TX register
	local c txt addr line k
	for c in 0 1; do
		if [ "$c" = 0 ]; then txt=$PC_T0; addr=$UART0_TX; else txt=$PC_T1; addr=$UART1_TX; fi
		case $addr in ""|none) continue ;; esac
		line=""
		for ((k = 0; k < ${#txt}; k++)); do line+="set {char}$addr = $(printf '%d' "'${txt:k:1}")"$'\n'; done
		line+="set {char}$addr = 13"$'\n'"set {char}$addr = 10"$'\n'
		target_in "cat > $RDIR/portcheck$c.gdb" <<<"$line"
	done
}

# ---- the two serial captures (cap0 = port picked as UART0, cap1 = UART1; one capture when both are the same port) ----
start_caps() {
	local cap dev
	U0CAP=cap0; U1CAP=cap1
	for cap in 0 1; do
		dev=$UART0; [ "$cap" = 1 ] && dev=$UART1
		if [ "$cap" = 1 ] && [ "$UART1" = "$UART0" ]; then U1CAP=cap0; target_sh "rm -f $RDIR/cap_uart1.pid"; continue; fi
		target_bg "echo \$\$ > $RDIR/cap_uart$cap.pid; ${ASKPASS_ENV}exec sudo $SUDO_A sh -c 'stty -F $dev $BAUD raw -echo -hupcl cs8 -parenb -cstopb -crtscts clocal && exec cat $dev' >> '$RLOG/sanity/cap$cap.cap' 2>> '$RLOG/sanity/cap$cap.err'"
	done
	sleep 2
	target_sh "kill -0 \$(cat $RDIR/cap_uart0.pid 2>/dev/null) 2>/dev/null && { [ ! -f $RDIR/cap_uart1.pid ] || kill -0 \$(cat $RDIR/cap_uart1.pid) 2>/dev/null; }"
}
stop_caps() {
	target_sh "for f in $RDIR/cap_*.pid; do [ -f \"\$f\" ] && kill \$(cat \"\$f\") 2>/dev/null; rm -f \"\$f\"; done; true" 2>/dev/null
	sleep 1
}

# ---- AUTO: which port is UART0 (I-Class) / UART1 (C-Class), and at which baud ----
# A background sweep: every port is read at once, baud by baud. In each baud step the I-Class runs its beacon program alone,
# then the C-Class runs its own (the two may print the same text, so they never run together). No UART TX register is written
# (a store to an unreachable UART can hang a core). Beacons: SCAN_ELF0 / SCAN_ELF1 from the tests file, else the ELFs of the
# first 'both' test. The sanity window shows a live per-port table; the result goes to the profile and the menu opens.
SCAN_WIN=${SCAN_WIN:-4}                 # seconds each core's beacon runs per baud step
scan_elfs() {  # -> SE0 SE1 (full paths on the FPGA PC, empty when none)
	local i
	SE0=${SCAN_ELF0:+$SANITY_DIR/$SCAN_ELF0}; SE1=${SCAN_ELF1:+$SANITY_DIR/$SCAN_ELF1}
	for i in "${!T_ID[@]}"; do
		[ "${T_KIND[i]}" = both ] || continue
		[ -z "$SE0" ] && [ -n "${T_E0[i]}" ] && SE0="$SANITY_DIR/${T_DIR[i]}/${T_E0[i]}"
		[ -z "$SE1" ] && [ -n "${T_E1[i]}" ] && SE1="$SANITY_DIR/${T_DIR[i]}/${T_E1[i]}"
	done
}
scan_start() {  # scan_start <tag> <baud>: one reader per port -> scan_<tag>_<k>.cap
	local k
	for k in "${!SPORTS[@]}"; do
		target_bg "echo \$\$ > $RDIR/scan_$k.pid; ${ASKPASS_ENV}exec sudo $SUDO_A sh -c 'stty -F ${SPORTS[k]} $2 raw -echo -hupcl cs8 -parenb -cstopb -crtscts clocal && exec cat ${SPORTS[k]}' > '$RLOG/sanity/scan_$1_$k.cap' 2>/dev/null"
	done
	sleep 1
}
scan_stop() { target_sh "for f in $RDIR/scan_*.pid; do [ -f \"\$f\" ] && kill \$(cat \"\$f\") 2>/dev/null; rm -f \"\$f\"; done; true" 2>/dev/null; }
scan_stats() {  # scan_stats <tag>: one line per port  k|bytes|printable|first readable text  (computed on the FPGA PC)
	target_sh "for k in $(seq -s ' ' 0 $(( ${#SPORTS[@]} - 1 ))); do f='$RLOG/sanity/scan_$1_'\$k.cap; [ -f \"\$f\" ] || { echo \"\$k|0|0|\"; continue; }; b=\$(stat -c %s \"\$f\"); p=\$(LC_ALL=C tr -cd '[:print:]\n\t' < \"\$f\" | wc -c); w=\$(LC_ALL=C tr -d '\r\000' < \"\$f\" | LC_ALL=C grep -a -m1 -oE '[[:print:]]*[[:alpha:]]{4,}[[:print:]]*' | cut -c1-44); echo \"\$k|\$b|\$p|\$w\"; done" 2>/dev/null
}
scan_draw() {  # scan_draw <stats> <label> <first|redraw>: the live block in the sanity window
	local line k b p w pct n=${#SPORTS[@]} mark
	[ "$3" = redraw ] && printf '\033[%dA' "$((n + 1))"
	printf '\033[K    %s\n' "$2"
	while IFS='|' read -r k b p w; do
		[ -n "$k" ] || continue
		pct=0; [ "${b:-0}" -gt 0 ] && pct=$(( p * 100 / b ))
		mark=" "; [ "${b:-0}" -ge 4 ] && [ "$pct" -ge 80 ] && [ -n "$w" ] && mark="*"
		printf '\033[K      %s %-16s %6s B %4s%%  %s\n' "$mark" "${SPORTS[k]}" "${b:-0}" "$pct" "$w"
	done <<<"$1"
}
beacon_start() {  # beacon_start <core>: run that core's beacon from its entry (loaded once by auto_uart)
	local c=$1 p; p=$(gdb_pane "$1")
	gdb_halt "$p" || return 1
	tmux send-keys -t "$p" C-l; sleep 0.2
	if [ -n "${SENT[c]:-}" ]; then gdb_send "$p" "jump *${SENT[c]}"; else gdb_load "$p" "$( [ "$c" = 0 ] && echo "$SE0" || echo "$SE1")" && gdb_cont "$p"; fi
}
scan_window() {  # scan_window <core> <baud> <tag>: capture all ports while one core's beacon runs; live table; -> WIN (stats)
	local t first=first
	scan_start "$3" "$2"
	beacon_start "$1"
	for ((t = 0; t < SCAN_WIN; t++)); do
		sleep 1; WIN=$(scan_stats "$3")
		scan_draw "$WIN" "@$2  $(cname "$1") beacon running ($((t + 1))/${SCAN_WIN}s)" "$first"; first=redraw
	done
	gdb_halt "$(gdb_pane "$1")"
	scan_stop
	WIN=$(scan_stats "$3")
	scan_draw "$WIN" "@$2  $(cname "$1") done" redraw
	target_sh "rm -f '$RLOG'/sanity/scan_$3_*.cap"
}
win_pick() {  # win_pick <stats>: the readable port of a window (most printable bytes), empty when none
	local k b p w best="" bb=0 pct
	while IFS='|' read -r k b p w; do
		[ -n "$k" ] && [ "${b:-0}" -ge 4 ] && [ -n "$w" ] || continue
		pct=$(( p * 100 / b )); [ "$pct" -ge 80 ] && [ "$p" -gt "$bb" ] && { best=${SPORTS[k]}; bb=$p; }
	done <<<"$1"
	echo "$best"
}
win_rows() {  # win_rows <baud> <core> <stats>: rows for uart_scan.txt
	local k b p w pct
	while IFS='|' read -r k b p w; do
		[ -n "$k" ] || continue; pct=0; [ "${b:-0}" -gt 0 ] && pct=$(( p * 100 / b ))
		printf '%-8s %-8s %-16s %7s %5s%%  %s\n' "$1" "$(cname "$2")" "${SPORTS[k]}" "${b:-0}" "$pct" "$w"
	done <<<"$3"
}
auto_uart() {
	local b bauds ip="" cp="" ib="" cb="" bi bc c t p
	mapfile -t SPORTS < <(target_sh "ls ${SANITY_PORT_GLOB:-/dev/ttyUSB* /dev/ttyACM*} 2>/dev/null")
	[ "${#SPORTS[@]}" -gt 0 ] || { record portcheck WARN "AUTO: no serial ports on the FPGA PC"; return; }
	bauds=$(printf '%s\n' "$BAUD" 115200 230400 460800 921600 57600 9600 | awk 'NF && !s[$0]++' | xargs)
	scan_elfs
	SENT=()
	echo; say "AUTO UART sweep: ports ${SPORTS[*]} | bauds $bauds | beacons: I-Class ${SE0##*/}, C-Class ${SE1##*/}"
	status "$SD" "SANITY: AUTO UART sweep - ports ${SPORTS[*]}, bauds $bauds"
	[ -n "${U0PANE:-}" ] && tmux set-option -p -t "$U0PANE" @name "AUTO sweep running (see the left pane)" 2>/dev/null
	[ -n "${U1PANE:-}" ] && tmux set-option -p -t "$U1PANE" @name "AUTO sweep running (see the left pane)" 2>/dev/null
	for c in 0 1; do                                          # load each beacon once; later steps only jump to its entry
		t=$([ "$c" = 0 ] && echo "$SE0" || echo "$SE1"); p=$(gdb_pane "$c")
		[ -n "$t" ] || { say "  no beacon ELF for the $(cname "$c") (set SCAN_ELF$c in the tests file)"; continue; }
		if gdb_load "$p" "$t"; then
			SENT[c]=$(tmux capture-pane -p -t "$p" | grep -oE 'Start address 0x[0-9a-fA-F]+' | tail -n 1 | awk '{print $3}')
		else
			say "  $(cname "$c"): could not load ${t##*/} - that core is left out of the sweep (see its GDB pane)"
			[ "$c" = 0 ] && SE0="" || SE1=""
		fi
	done
	printf '%-8s %-8s %-16s %7s %6s  %s\n' baud core port bytes print "first readable text" > "$OUT/uart_scan.txt"
	for b in $bauds; do
		bi=""; bc=""
		if [ -n "$SE0" ]; then scan_window 0 "$b" i; bi=$(win_pick "$WIN"); win_rows "$b" 0 "$WIN" >> "$OUT/uart_scan.txt"; fi
		if [ -n "$SE1" ]; then scan_window 1 "$b" c; bc=$(win_pick "$WIN"); win_rows "$b" 1 "$WIN" >> "$OUT/uart_scan.txt"; fi
		[ -n "$bi" ] && [ -z "$ip" ] && { ip=$bi; ib=$b; }
		[ -n "$bc" ] && [ -z "$cp" ] && { cp=$bc; cb=$b; }
		if [ -n "$bi" ] && [ -n "$bc" ]; then ip=$bi; cp=$bc; ib=$b; cb=$b; break; fi
		{ [ -z "$SE0" ] || [ -n "$ip" ]; } && { [ -z "$SE1" ] || [ -n "$cp" ]; } && [ -n "$ip$cp" ] && break
	done
	echo
	if [ -n "$ip" ] && [ -n "$cp" ] && [ "$ib" != "$cb" ]; then
		UART0=$ip; UART1=$cp; BAUD=$ib; PORTS_OK=0
		record portcheck WARN "AUTO: I-Class on $UART0 @$ib, C-Class on $UART1 @$cb - built for different clocks; BAUD = $ib (I-Class). Rebuild one, or run the C-Class at $cb (sanity/uart_scan.txt)"
	elif [ -n "$ip" ] && [ -n "$cp" ]; then
		UART0=$ip; UART1=$cp; BAUD=$ib; PORTS_OK=1
		t="UART0 (I-Class) = $UART0, UART1 (C-Class) = $UART1 @$BAUD"
		[ "$UART0" = "$UART1" ] && { UART_MODE=single; : > "$SD/.single_uart"; t+=" - ONE shared UART: profile set to UART_MODE=single (cores run one after another)"; }
		record portcheck AUTO "$t (sanity/uart_scan.txt)"
	elif [ -n "$ip" ]; then
		UART0=$ip; BAUD=$ib; PORTS_OK=0
		[ "$UART1" = "$UART0" ] && for t in "${SPORTS[@]}"; do [ "$t" != "$UART0" ] && { UART1=$t; break; }; done
		record portcheck WARN "AUTO: I-Class on $UART0 @$BAUD; no readable C-Class text$([ -z "$SE1" ] && echo ' (no C-Class beacon could run)') - UART1 left at $UART1 (sanity/uart_scan.txt)"
	elif [ -n "$cp" ]; then
		UART1=$cp; BAUD=$cb; PORTS_OK=0
		record portcheck WARN "AUTO: C-Class on $UART1 @$BAUD; no readable I-Class text - UART0 left at $UART0 (sanity/uart_scan.txt)"
	else
		record portcheck WARN "AUTO: no readable text on any port at any baud - ports left as $UART0 / $UART1 @$BAUD (sanity/uart_scan.txt)"
	fi
	profile_save "$PROFILE"
	label_uart_panes
}

port_check() {  # each GDB writes a text straight into its UART's transmit register; the capture that shows it is that UART
	local t0=$PC_T0 t1=$PC_T1 o0 o1 a b i0 i1 c0 c1 c addr p
	say "port check: GDB :3333 writes '$t0' to UART0 ($UART0_TX), GDB :3334 writes '$t1' to UART1 ($UART1_TX)"
	gdb_halt "$G0"; gdb_halt "$G1"
	make_portcheck_files
	local A=$U0CAP B=$U1CAP                                    # A = capture currently used as UART0, B = as UART1
	o0=$(fsize "$A"); o1=$(fsize "$B")
	for c in 0 1; do
		addr=$([ "$c" = 0 ] && echo "$UART0_TX" || echo "$UART1_TX"); p=$(gdb_pane "$c")
		case $addr in ""|none) say "  $(cname "$c"): TX address disabled in the profile - skipped"; continue ;; esac
		tmux send-keys -t "$p" C-l; sleep 0.2
		gdb_send "$p" "source $RDIR/portcheck$c.gdb"; gdb_wait "$p" 60
		if tmux capture-pane -p -t "$p" | grep -q 'Cannot access memory'; then        # never write that address again
			[ "$c" = 0 ] && UART0_TX=none || UART1_TX=none
			record portcheck NOTE "$(cname "$c") cannot write its UART TX $addr (Cannot access memory) - disabled in the profile (UART${c}_TX=none); AUTO finds this core by running its program instead"
		fi
	done
	sleep 2
	a=$(ffrom "$A" "$o0"); b=$(ffrom "$B" "$o1")
	i0=$(grep -ac "Port check.*Hart Id = 0" <<<"$a"); i1=$(grep -ac "Port check.*Hart Id = 0" <<<"$b")
	c0=$(grep -ac "Port check.*Hart Id = 1" <<<"$a"); c1=$(grep -ac "Port check.*Hart Id = 1" <<<"$b")
	if [ "$i0" -gt 0 ] && [ "$c1" -gt 0 ]; then
		PORTS_OK=1
		record portcheck PASS "Hart Id = 0 (I-Class) on $UART0 = UART0, Hart Id = 1 (C-Class) on $UART1 = UART1"
	elif [ "$i1" -gt 0 ] && [ "$c0" -gt 0 ]; then
		U0CAP=$B; U1CAP=$A; PORTS_OK=1
		local t=$UART0; UART0=$UART1; UART1=$t
		record portcheck SWAPPED "Hart Id = 0 (I-Class) arrived on $UART0 - now UART0 (I-Class) = $UART0, UART1 (C-Class) = $UART1 (saved)"
		label_uart_panes
	elif [ "$i0" -gt 0 ] && [ "$UART1_TX" = none ] && [ "$PORTS_OK" = 1 ]; then
		record portcheck PASS "I-Class line seen on $UART0; C-Class port $UART1 from AUTO (UART1_TX=none, not written)"
	elif [ "$i0" -gt 0 ] && [ "$UART1_TX" = none ]; then
		record portcheck WARN "I-Class confirmed on $UART0; C-Class not checked (UART1_TX=none) - use u (AUTO) to find its port"
	else
		PORTS_OK=0
		record portcheck WARN "port-check lines not seen as expected (Hart Id = 0: port A $i0 / port B $i1, Hart Id = 1: A $c0 / B $c1) - ports used as picked; check the TX addresses in the profile"
	fi
	profile_save "$PROFILE"
}

label_uart_panes() {  # the live pane that tails cap0 / cap1 gets the name of the UART that capture really is
	local l0="UART0 · I-Class · $UART0 @$BAUD (live)" l1="UART1 · C-Class · $UART1 @$BAUD (live)"
	if [ "$U0CAP" = cap1 ]; then local t=$l0; l0=$l1; l1=$t; fi
	[ -n "${U0PANE:-}" ] && tmux set-option -p -t "$U0PANE" @name "$l0" 2>/dev/null
	[ -n "${U1PANE:-}" ] && tmux set-option -p -t "$U1PANE" @name "$l1" 2>/dev/null
	return 0
}

CLEANED=0
engine_cleanup() {  # stop the serial captures (and nothing else; Exit runs the full stop)
	[ "$CLEANED" = 1 ] && return 0
	CLEANED=1
	trap - EXIT HUP TERM
	link_ok && target_sh "for f in $RDIR/cap_*.pid; do [ -f \"\$f\" ] && kill \$(cat \"\$f\") 2>/dev/null; rm -f \"\$f\"; done; true" 2>/dev/null
	rm -f "$OUT/.poll0" "$OUT/.poll1" "$OUT/.both" "$OUT/run.env"
}

save_full() { cap_from uart0 0 > "$OUT/uart0_full.log" 2>/dev/null; cap_from uart1 0 > "$OUT/uart1_full.log" 2>/dev/null; }

exit_all() {  # EXIT: save, stop the captures, then the full stop of the session (OpenOCD, GDBs, tmux, ssh)
	save_full
	engine_cleanup
	status "$SD" "SANITY: exit - closing the whole session"
	say "closing OpenOCD, both GDBs, tmux and the ssh link; logs are saved in $SD"
	setsid bash "$HERE/fpga.sh" stop </dev/null >/dev/null 2>&1 &
	sleep "${EXIT_WAIT:-60}"                                  # the stop ends this pane long before
	exit 0
}

show_menu() {
	local i
	echo
	echo "  ==================================== SANITY TESTS ===================================="
	if single_uart; then
		printf '  ONE UART %s @%s (I-Class + C-Class) · tests %s · both-core tests run %s · ports %s\n' "$UART0" "$BAUD" "${TESTS_FILE##*/}" \
			"$(for c in $SEQ_ORDER; do printf '%s ' "$(cname "$c")"; done | sed 's/ $//; s/ / then /')" "$([ "$PORTS_OK" = 1 ] && echo checked || echo 'NOT checked')"
	else
		printf '  UART0 = I-Class (GDB :3333) = %s     UART1 = C-Class (GDB :3334) = %s     @%s · tests %s · ports %s\n' \
			"$UART0" "$UART1" "$BAUD" "${TESTS_FILE##*/}" "$([ "$PORTS_OK" = 1 ] && echo checked || echo 'NOT checked')"
	fi
	for i in "${!T_ID[@]}"; do
		printf '   %2d) [%s] %-32s %s\n' $((i + 1)) "$([ "${ON[i]}" = 1 ] && echo x || echo ' ')" "${T_ID[i]}" "${T_TITLE[i]}"
	done
	echo "  numbers = tick/untick   a = run ALL   r or Enter = run ticked   n = untick all   p = port check   u = UART AUTO search   x = EXIT"
}

run_set() {  # run_set <all|ticked>: run the tests, one report section per run
	local how=$1 i ids=() id
	for i in "${!T_ID[@]}"; do [ "$how" = all ] || [ "${ON[i]}" = 1 ] && ids+=("$i"); done
	[ "${#ids[@]}" -gt 0 ] || { echo "  nothing ticked"; return 1; }
	RUN_NO=$((RUN_NO + 1)); N_PASS=0; N_FAIL=0; N_OTHER=0; STOP_ALL=0
	DEFAULT_TESTS=""; for i in "${!T_ID[@]}"; do [ "${ON[i]}" = 1 ] && DEFAULT_TESTS+="${T_ID[i]} "; done; profile_save "$PROFILE"
	local ns=0 ans; STRESS_RUN_SECS=""
	for i in "${ids[@]}"; do [ "${T_KIND[i]}" = stress ] && ns=$((ns + 1)); done
	if [ "$ns" -gt 0 ]; then
		[ "$ns" -gt 1 ] && echo "  $ns stress tests ticked: with 0, each runs until you press s, then the next one starts"
		while :; do
			read -r -p "  stress tests: run for how many minutes each? (0 = until you stop it) [$STRESS_MINUTES]: " ans || ans=""
			ans=${ans:-$STRESS_MINUTES}; [[ $ans =~ ^[0-9]+$ ]] && break; echo "  type a number of minutes, or 0"
		done
		STRESS_RUN_SECS=$(( 10#$ans * 60 ))
	fi
	{ echo; echo "== run $RUN_NO  $(date '+%F %T')  ($how): $(for i in "${ids[@]}"; do printf '%s ' "${T_ID[i]}"; done)$([ -n "$STRESS_RUN_SECS" ] && { [ "$STRESS_RUN_SECS" = 0 ] && echo '  [stress: until stopped]' || echo "  [stress: $((STRESS_RUN_SECS / 60)) min]"; })"; } >> "$REPORT"
	: > "$SD/.test_running"
	status "$SD" "SANITY: run $RUN_NO start ($how)"
	[ "$PORTS_OK" = 1 ] || port_check
	for i in "${ids[@]}"; do
		id=${T_ID[i]}
		if [ "$STOP_ALL" = 1 ]; then record "$id" SKIPPED "run stopped"
		elif ! link_ok; then record "$id" ERROR "ssh link to the FPGA PC is gone"; STOP_ALL=1
		else run_test "$i"; CUR_TEST=""; fi
	done
	save_full
	echo "-- run $RUN_NO result: $N_PASS passed, $N_FAIL failed/error, $N_OTHER skipped/aborted" >> "$REPORT"
	rm -f "$SD/.test_running"; [ -f "$SD/.stop_req" ] && : > "$SD/.judged"      # Ctrl-b Q waits for this before it tears down
	status "$SD" "SANITY: run $RUN_NO done - $N_PASS passed, $N_FAIL failed/error, $N_OTHER skipped/aborted"
	echo; say "run $RUN_NO: $N_PASS passed, $N_FAIL failed/error, $N_OTHER skipped/aborted   report: $REPORT"
	return 0
}

after_run() {  # after_run <all|ticked>: ask whether to exit
	local ans
	if [ "$1" = all ]; then
		read -r -p "  All tests done. Exit and save everything? [Y/n] " ans || ans=y
		[[ $ans =~ ^[Nn] ]] || exit_all
	else
		read -r -p "  Done. Exit? [y/N] " ans || ans=n
		[[ $ans =~ ^[Yy] ]] && exit_all
	fi
	return 0
}

engine() {
	# shellcheck disable=SC1090
	. "$1"; . "$TESTS_FILE"; . "$PANES"          # run.env, the test list, pane ids (OCD G0 G1 HAVE_ASKPASS)
	profile_load "$PROFILE"
	ASKPASS_ENV=""; SUDO_A=""
	[ "${HAVE_ASKPASS:-0}" = 1 ] && { ASKPASS_ENV="SUDO_ASKPASS=$RDIR/askpass "; SUDO_A="-A"; }
	OUT=$SD/sanity; REPORT=$OUT/report.txt; touch "$REPORT"
	N_PASS=0; N_FAIL=0; N_OTHER=0; STOP_ALL=0; ABORT=0; RUN_NO=0; CUR_TEST=""
	[ "${REMOTE:-0}" = 1 ] && use_ssh() { true; }            # never run on this PC by accident if the socket disappears
	trap engine_cleanup EXIT
	trap '[ -n "$CUR_TEST" ] && record "$CUR_TEST" ABORTED "session or sanity window closed while it ran"; engine_cleanup; exit 1' HUP TERM
	trap 'STOP_ALL=1' INT
	status "$SD" "SANITY: start - UART0 (I-Class) $UART0, UART1 (C-Class) $UART1 @ $BAUD, ${UART_MODE:-dual} UART, tests ${TESTS_FILE##*/}, profile $(basename "$PROFILE" .mc)"
	single_uart && : > "$SD/.single_uart"

	if [ "${STANDALONE:-0}" = 1 ]; then
		# the debug session's logging relays still read the same ttys; a second reader would split the bytes with the sanity capture
		target_sh "for f in $RDIR/relay_*.pid; do [ -f \"\$f\" ] && kill \$(cat \"\$f\") 2>/dev/null; rm -f \"\$f\"; done; true" 2>/dev/null
		local n; n=$(close_gtkterm)
		if [ "${n:-0}" -gt 0 ]; then
			echo "  $n gtkterm window(s) still hold the serial ports. Close them by hand, then press Enter."
			read -r _ || true
		fi
	fi

	local p i ok
	for p in "$G0" "$G1"; do
		ok=0
		for ((i = 0; i < 90; i++)); do                           # GDB starts only once OpenOCD listens; stop early if OpenOCD failed
			gdb_idle "$p" && { ok=1; break; }
			[ -f "$SD/.ocd_fail" ] && break
			sleep 1
		done
		if [ $ok = 0 ] && [ -f "$SD/.ocd_fail" ]; then
			record setup ERROR "OpenOCD stopped: $(cat "$SD/.ocd_fail")"; read -r -p "  press Enter to close everything " _; exit_all
		fi
		# only a real GDB that is busy gets a Ctrl-C; a pane still waiting for the port is left alone
		[ $ok = 1 ] || { tmux capture-pane -p -t "$p" | grep -q 'localhost:333[34]' && gdb_halt "$p" && ok=1; }
		[ $ok = 1 ] || { record setup ERROR "GDB pane $p never reached its (gdb) prompt - see the OpenOCD pane and gdb_cpu*.log"; read -r -p "  press Enter to close everything " _; exit_all; }
		tmux send-keys -t "$p" C-l; sleep 0.3
		gdb_send "$p" "info program"; gdb_wait "$p" 10
		if tmux capture-pane -p -t "$p" | grep -q "not being run"; then
			record setup ERROR "GDB pane $p is not connected to OpenOCD (target remote failed?)"; read -r -p "  press Enter to close everything " _; exit_all
		fi
		gdb_send "$p" "set confirm off"; gdb_wait "$p" 5
		gdb_send "$p" "set pagination off"; gdb_wait "$p" 5
		gdb_send "$p" "set height 0"; gdb_wait "$p" 5
	done

	# AUTO runs before the captures: it reads every port itself (two readers on one port would split the bytes)
	[ "${UART_AUTO:-0}" = 1 ] && auto_uart
	if ! start_caps; then
		echo "  the serial capture stopped right away:"; target_sh "cat '$RLOG/sanity/cap0.err' '$RLOG/sanity/cap1.err' 2>/dev/null" | head -n 5
		record capture ERROR "could not read the serial ports (check the ports and baud in profile $(basename "$PROFILE"), and sudo)"
		read -r -p "  press Enter to close everything " _ || true
		exit_all
	fi
	label_uart_panes
	say "capturing UART0 (I-Class) $UART0 and UART1 (C-Class) $UART1 @ $BAUD"

	ON=(); local i t cmd
	for i in "${!T_ID[@]}"; do
		ON[i]=1
		if [ -n "$DEFAULT_TESTS" ]; then case " $DEFAULT_TESTS " in *" ${T_ID[i]} "*) ;; *) ON[i]=0 ;; esac; fi
	done
	while :; do
		show_menu
		STOP_ALL=0
		read -r -p "  > " cmd || cmd=x
		case $cmd in
			a|A)     run_set all && after_run all ;;
			r|R|"")  run_set ticked && after_run ticked ;;
			n|N)     for i in "${!T_ID[@]}"; do ON[i]=0; done ;;
			p|P)     port_check ;;
			u|U)     stop_caps; auto_uart; start_caps || record capture ERROR "captures did not restart after the UART search" ;;
			x|X)     exit_all ;;
			*) for t in $cmd; do
				if [[ $t =~ ^[0-9]+$ ]] && t=$((10#$t)) && [ "$t" -ge 1 ] && [ "$t" -le "${#T_ID[@]}" ]; then
					[ "${ON[t-1]}" = 1 ] && ON[t-1]=0 || ON[t-1]=1
				else echo "  '$t' is not a menu choice"; fi
			done ;;
		esac
	done
}

case "${1:-}" in
	_engine)    engine "$2"; exit $? ;;
	--session)  PROFILE=$2; launcher session ;;
	-h|--help)  sed -n '2,10p' "$0" ;;
	"")         launcher standalone ;;
	*)          die "unknown option $1 (see --help)" ;;
esac
