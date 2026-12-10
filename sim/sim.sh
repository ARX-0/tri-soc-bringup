#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# sim/sim.sh - Tri-SoC simulation runs (started by ./bringup.sh -> 3).
#
#   sim.sh          menu: 1 interactive (tmux: SIM | OpenOCD | UART | GDB)  2 headless batch  3 stop  4 clean bin/
#   sim.sh stop     stop the simulator, OpenOCD and the tmux session
#   sim.sh _pane_*  internal: the programs of the tmux panes (this script re-enters itself)
#
# Paths come from local/bringup.conf (lib/finder.sh). The log folder is asked every run; each run is logged in
# <log folder>/sim_session/<date-time>/. Helpers: sim/generate_codemem.sh, sim/save_sim.sh, sim/clean_bin.sh.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=sim/sdk_common.sh
. "$ROOT/sim/sdk_common.sh"
load_conf
export TRISOC_ROOT SDK_ROOT       # the helper scripts read these (and RESULTS_DIR, set once the log folder is known)
start_logging() { ask_log_root; export RESULTS_DIR="$SIM_RESULTS"; }
export PATH="$SIM_TOOLS_PATH:$PATH"
SELF=$(readlink -f "${BASH_SOURCE[0]}")

SESSION=trisoc_sim
SIM_TAG=trisoc_gdb_sim        # process name of the running simulator
RBB_PORT=10000                # simulator remote-bitbang JTAG port (OpenOCD connects here)
VCD_LIMIT_GB=20               # guard stops the sim at this VCD size
MIN_FREE_START_GB=40          # trace modes refuse to start below this much free disk
MIN_FREE_RUN_GB=10            # guard stops the sim below this much free disk
BATCH_MIN_FREE_GB=12          # batch refuses to start below this (code.mem + isoc/csoc.mem need ~9-13 GB)
BATCH_TIMEOUT_DEFAULT=600     # default run-time limit of a batch run (seconds)
RTL_DUMPS="crtl.dump irtl.dump irtl.time rtl*.dump"
CORE=csoc; GDB_PORT=3334; ULOG=uart1_log; CORE_NAME=C-Class; ELF=""

set_core() {
	case $1 in
		csoc) GDB_PORT=3334; ULOG=uart1_log; CORE_NAME=C-Class ;;   # C-Class = hart 1 -> UART1, OpenOCD cpu1
		isoc) GDB_PORT=3333; ULOG=uart0_log; CORE_NAME=I-Class ;;   # I-Class = hart 0 -> UART0, OpenOCD cpu0
		*) die "bad target $1 (csoc|isoc)" ;;
	esac
	CORE=$1
}
load_env() {  # load_env <session folder>: panes read the choices made at start
	# shellcheck disable=SC1091
	[ -f "$1/run.env" ] && . "$1/run.env"
}

ask()        { local v; read -r -p "  $1 [$2]: " v; echo "${v:-$2}"; }                  # ask <question> <default>
ask_yes()    { local v def=${2:-n}; read -r -p "  $1 [$([ "$def" = y ] && echo Y/n || echo y/N)]: " v; v=${v:-$def}; [[ $v =~ ^[Yy] ]]; }   # ask_yes <question> [y|n default]
sim_alive()  { pgrep -f "^$SIM_TAG( |$)" >/dev/null; }
size_gb()    { [ -f "$1" ] && echo $(( $(stat -c %s "$1") / 1073741824 )) || echo 0; }
resolve_fp() { sdk_build_dir "$@"; }   # resolve_fp <program> <soc>: SDK example folder of the program (sim/sdk_common.sh)

# ---- tmux pane programs (this script re-enters itself: sim.sh _pane_xxx <session-folder>) ----
wait_port_pane() {  # <folder> <port> <seconds> <who>
	local i
	for ((i = 0; i < $3; i++)); do port_up "$2" && return 0; sleep 1; done
	status "$1" "$4: TIMEOUT - port $2 not open after $3 s"
	echo "TIMEOUT: port $2 not open after $3 s"; return 1
}
wait_ready() { until [ -e "$1/.ready" ]; do sleep 0.2; done; }

pane_sim() {
	local d=$1 args=$2
	load_env "$d"; wait_ready "$d"
	status "$d" "SIM: starting ./out $args"
	cd "$BIN_DIR" || exit 1
	# shellcheck disable=SC2086   # $args is a list of plusargs
	(exec -a "$SIM_TAG" ./out $args)
	status "$d" "SIM: exited (code $?)"
	echo "sim exited"; read -r
}
pane_ocd() {
	local d=$1
	load_env "$d"; wait_ready "$d"
	echo "waiting for the sim to open port $RBB_PORT ..."
	wait_port_pane "$d" $RBB_PORT 120 SIM || { read -r; return; }
	status "$d" "SIM: port $RBB_PORT up"
	status "$d" "OPENOCD: starting"
	"$SIM_OPENOCD" -f "$SIM_OCD_CFG"
	status "$d" "OPENOCD: exited (code $?)"
	echo "OpenOCD exited"; read -r
}
pane_uart() {
	local d=$1
	load_env "$d"; wait_ready "$d"
	echo "waiting for the sim before showing $ULOG ..."
	wait_port_pane "$d" $RBB_PORT 120 SIM || { read -r; return; }
	tail -n +1 -F "$BIN_DIR/$ULOG"
}
pane_gdb() {
	local d=$1 mode
	load_env "$d"; wait_ready "$d"
	echo "waiting for OpenOCD to open GDB port $GDB_PORT ($CORE_NAME) - up to 10 min in simulation ..."
	wait_port_pane "$d" "$GDB_PORT" 720 OPENOCD || { read -r; return; }
	status "$d" "OPENOCD: GDB port $GDB_PORT up"
	if [ ! -s "$BIN_DIR/code.mem" ]; then mode="WARNING: bin/code.mem missing or empty - $CORE_NAME has no program"
	elif [ -n "$ELF" ] && [ "$ELF" -nt "$BIN_DIR/code.mem" ]; then mode="WARNING: $(basename "$ELF") is newer than bin/code.mem - regenerate code.mem"
	else mode="program from bin/code.mem (no GDB load)"; fi
	status "$d" "GDB: attaching to $CORE_NAME - $mode"
	cat <<-HINT
	  $mode
	  GDB runs: set remotetimeout unlimited / target remote localhost:$GDB_PORT   ($CORE_NAME is halted)
	  c                               continue          |  Ctrl+C  stop the CPU
	  info registers pc mcause mtval  where it is / why (mcause 5 = load fault, 7 = store fault)
	  x/4wx <addr>                    read memory / registers
	  ${ELF:+file $ELF ; load         load a program yourself (slow over simulated JTAG)}
	  Do NOT use 'monitor reset'.   Stop everything: bash $SELF stop   |   detach: Ctrl+b d
	HINT
	"$SIM_GDB" -q -ex "set remotetimeout unlimited" -ex "target remote localhost:$GDB_PORT"
	status "$d" "GDB: exited"
	echo "GDB exited. Stop everything with: bash $SELF stop"; read -r
}

# ---- guard (trace modes): stops the sim at RESULT:, a huge VCD or low disk, then collects the dumps ----
stop_sim() {  # <folder> <reason>
	status "$1" "GUARD: stopping sim - $2"
	pkill -INT -f "^$SIM_TAG( |$)"
	local i; for ((i = 0; i < 30; i++)); do sim_alive || return 0; sleep 1; done
	pkill -TERM -f "^$SIM_TAG( |$)"; sleep 3; sim_alive && pkill -KILL -f "^$SIM_TAG( |$)"
}
collect_dumps() {  # <folder>: move the VCD and rtl dumps out of bin/ (same disk, instant)
	local d=$1 f moved=""
	if [ -f "$VCD" ]; then mv -f "$VCD" "$d/" && moved+=" vlt_dump.vcd($(du -h "$d/vlt_dump.vcd" | cut -f1))"; fi
	for f in $RTL_DUMPS; do [ -f "$BIN_DIR/$f" ] && mv -f "$BIN_DIR/$f" "$d/" && moved+=" $f"; done
	[ -n "$moved" ] && status "$d" "GUARD: moved to session folder:$moved"
	return 0
}
guard() {
	local d=$1 t0 last=0 now v fr reason=""
	load_env "$d"; wait_ready "$d"
	echo "guard: VCD limit ${VCD_LIMIT_GB} GB, min free ${MIN_FREE_RUN_GB} GB, stop 2 s after RESULT on $ULOG"
	wait_port_pane "$d" $RBB_PORT 300 "GUARD(sim)" || return
	t0=$(date +%s)
	while sim_alive; do
		now=$(date +%s); v=$(size_gb "$VCD"); fr=$(free_gb)
		[ $((now - last)) -ge 30 ] && { status "$d" "GUARD: VCD ${v} GB, free ${fr} GB"; last=$now; }
		[ "$v" -ge "$VCD_LIMIT_GB" ] && { reason="VCD reached ${v} GB (limit ${VCD_LIMIT_GB})"; break; }
		[ "$fr" -lt "$MIN_FREE_RUN_GB" ] && { reason="free disk ${fr} GB < ${MIN_FREE_RUN_GB}"; break; }
		if [ -f "$BIN_DIR/$ULOG" ] && [ "$(stat -c %Y "$BIN_DIR/$ULOG")" -ge "$t0" ] && grep -aq 'RESULT:' "$BIN_DIR/$ULOG"; then
			status "$d" "GUARD: $ULOG $(grep -a 'RESULT:' "$BIN_DIR/$ULOG" | tail -1)"
			sleep 2; reason="RESULT seen on $ULOG"; break
		fi
		sleep 2
	done
	if [ -n "$reason" ]; then stop_sim "$d" "$reason"; else status "$d" "GUARD: sim exited on its own"; fi
	collect_dumps "$d"
	status "$d" "GUARD: done. OpenOCD/GDB lost the target - run: bash $SELF stop"
	echo "guard done"
}

# ---- start-up questions ----
choose_mode() {  # sets SIM_ARGS_SEL and TRACE (SIM_ARGS env skips the question)
	if [ -n "${SIM_ARGS+x}" ]; then
		SIM_ARGS_SEL=$SIM_ARGS
	else
		echo; echo "  dump mode?   1) UART only (no dumps)   2) +trace (waveform)   3) +trace +rtldump      free disk: $(free_gb) GB"
		case "$(ask 'choose' 1)" in
			1) SIM_ARGS_SEL="" ;;
			2) SIM_ARGS_SEL="+trace" ;;
			3) SIM_ARGS_SEL="+trace +rtldump" ;;
			*) die "no mode chosen" ;;
		esac
	fi
	TRACE=0; [[ $SIM_ARGS_SEL == *+trace* ]] && TRACE=1
	if [ "$TRACE" = 1 ]; then
		[ "$(free_gb)" -ge "$MIN_FREE_START_GB" ] || die "only $(free_gb) GB free - need ${MIN_FREE_START_GB} GB for a trace run"
		if [ -f "$VCD" ]; then
			ask_yes "old $VCD ($(du -h "$VCD" | cut -f1)) exists - delete it?" || die "aborted (old VCD kept)"
			rm -f "$VCD"
		fi
	fi
}
choose_target() {  # $1 = "3" also offers isoc_csoc (batch only)
	echo; echo "  target?   1) csoc (C-Class)   2) isoc (I-Class)${1:+   3) isoc_csoc}"
	case "$(ask 'choose' 1)" in
		1) TARGET=csoc ;; 2) TARGET=isoc ;;
		3) [ -n "${1:-}" ] || die "no target chosen"; TARGET=isoc_csoc ;;
		*) die "no target chosen" ;;
	esac
}

# ---- 1. interactive run ----
do_run() {
	command -v tmux >/dev/null || die "tmux not installed: sudo apt install tmux"
	[ -x "$SIM_OUT" ] || die "$SIM_OUT missing - build the sim first"
	tmux has-session -t "$SESSION" 2>/dev/null && die "session '$SESSION' already running: tmux attach -t $SESSION   (or: bash $SELF stop)"
	local p; for p in $RBB_PORT 3333 3334; do port_up "$p" && die "port $p in use - an old sim/OpenOCD is running. Run: bash $SELF stop"; done

	local TARGET SIM_ARGS_SEL TRACE program fp
	start_logging
	choose_target; set_core "$TARGET"
	choose_mode
	program=$(ask "program name, for the GDB 'file' hint (blank = none)" "")
	ELF=""
	if [ -n "$program" ]; then
		fp=$(resolve_fp "$program" "$TARGET")
		if [ -n "$fp" ]; then ELF="$SDK_EXAMPLES/$fp/output/$program.shakti"
		else say "program '$program' not found in the SDK Makefile - no ELF hint"; fi
	fi

	local d; d=$(new_session "$SIM_LOGS" sim)
	printf 'CORE=%q\nGDB_PORT=%q\nULOG=%q\nCORE_NAME=%q\nELF=%q\n' "$CORE" "$GDB_PORT" "$ULOG" "$CORE_NAME" "$ELF" > "$d/run.env"
	status "$d" "SESSION: start ($CORE_NAME, GDB port $GDB_PORT, UART $ULOG, plusargs='$SIM_ARGS_SEL')"
	say "logs: $d"

	local q_self q_d q_args sim ocd uart gdb
	q_self=$(printf %q "$SELF"); q_d=$(printf %q "$d"); q_args=$(printf %q "$SIM_ARGS_SEL")
	sim=$(tmux new-session -d -s "$SESSION" -n sim -x 200 -y 50 -P -F '#{pane_id}' "bash $q_self _pane_sim $q_d $q_args") || die "tmux failed to start"
	ocd=$(tmux split-window -h -t "$sim"  -P -F '#{pane_id}' "bash $q_self _pane_ocd $q_d")
	uart=$(tmux split-window -v -t "$sim" -P -F '#{pane_id}' "bash $q_self _pane_uart $q_d")
	gdb=$(tmux split-window -v -t "$ocd"  -P -F '#{pane_id}' "bash $q_self _pane_gdb $q_d")
	tmux set-option -t "$SESSION" mouse on
	tmux_look "$SESSION:sim"
	label "$sim"  "SIM  ./out"                       colour17  sim     "$d"
	label "$ocd"  "OpenOCD"                          colour58  openocd "$d"
	label "$uart" "${ULOG%_log} ($CORE_NAME)"        colour235 "${ULOG%_log}" "$d"
	label "$gdb"  "GDB ($CORE_NAME, port $GDB_PORT)" colour22  gdb     "$d"
	if [ "$TRACE" = 1 ]; then   # guard runs in its own window (Ctrl+b 1 to look at it)
		local grd; grd=$(tmux new-window -d -t "$SESSION" -n guard -P -F '#{pane_id}' "bash $q_self _guard $q_d")
		tmux pipe-pane -o -t "$grd" "cat >> $q_d/guard.log"
	fi
	tmux select-pane -t "$gdb"
	touch "$d/.ready"           # panes start their programs only now, so the logs miss nothing

	echo "  detach: Ctrl+b d   |   stop: bash $SELF stop"
	if [ -n "${TMUX:-}" ]; then tmux switch-client -t "$SESSION"; else tmux attach -t "$SESSION"; fi
	say "re-attach: tmux attach -t $SESSION   |   stop: bash $SELF stop"
}

# ---- 2. headless batch: compile -> code.mem -> run -> log -> optional save ----
do_batch() {
	tmux has-session -t "$SESSION" 2>/dev/null && die "interactive session '$SESSION' is running - stop it first: bash $SELF stop"
	port_up $RBB_PORT && die "port $RBB_PORT in use - an old sim is running: bash $SELF stop"
	[ -x "$SIM_OUT" ] || die "$SIM_OUT missing - build the sim first"
	[ "$(free_gb)" -ge "$BATCH_MIN_FREE_GB" ] || die "only $(free_gb) GB free - need $BATCH_MIN_FREE_GB GB (code.mem + isoc/csoc.mem need ~9-13 GB)"

	local TARGET SIM_ARGS_SEL TRACE program tag timeout dosave=0 force=0 keepmem=0 dostop="RESULT:" compile=1
	start_logging
	program=$(ask "program name (as in the SDK Makefile)" "")
	[ -n "$program" ] || die "program name required"
	choose_target 3
	tag=$(ask "tag for the saved folder (blank = none)" "")
	timeout=$(ask "run time limit in seconds" "$BATCH_TIMEOUT_DEFAULT")
	dostop=$(ask "stop 2 s after this text appears on the UART" "RESULT:")
	compile=0; ask_yes "compile the program first (make software)?" y && compile=1
	ask_yes "save results with save_sim.sh afterwards?" && dosave=1
	if [ $dosave = 1 ]; then
		ask_yes "overwrite the saved folder if it already exists?" && force=1
		ask_yes "keep code.mem/isoc.mem/csoc.mem/out in the saved folder (GBs)?" && keepmem=1
	fi
	choose_mode

	local isoc_fp="" csoc_fp="" isoc_elf="" csoc_elf="" soc fp outdir elf
	for soc in isoc csoc; do
		[[ $TARGET == "$soc" || $TARGET == isoc_csoc ]] || continue
		fp=$(resolve_fp "$program" "$soc")
		[ -n "$fp" ] || die "cannot resolve '$program' for $soc - is it in the SDK Makefile?"
		outdir="$SDK_EXAMPLES/$fp/output"
		if [ "$TARGET" = isoc_csoc ]; then elf="$outdir/${program}_$soc.shakti"; else elf="$outdir/$program.shakti"; fi
		if [ "$soc" = isoc ]; then isoc_fp=$fp isoc_elf=$elf; else csoc_fp=$fp csoc_elf=$elf; fi
	done

	if [ $compile = 1 ]; then
		for soc in isoc csoc; do
			[[ $TARGET == "$soc" || $TARGET == isoc_csoc ]] || continue
			say "compile: make software PROGRAM=$program TARGET=$soc"
			(cd "$SDK_ROOT" && make software PROGRAM="$program" TARGET="$soc") || die "$soc compile failed"
			if [ "$TARGET" = isoc_csoc ]; then   # both builds share one output folder: keep a copy per soc before the next build
				fp=$isoc_fp; [ "$soc" = csoc ] && fp=$csoc_fp
				local ext; for ext in shakti o dump; do
					[ -f "$SDK_EXAMPLES/$fp/output/$program.$ext" ] && cp "$SDK_EXAMPLES/$fp/output/$program.$ext" "$SDK_EXAMPLES/$fp/output/${program}_$soc.$ext"
				done
			fi
		done
	fi
	[[ $TARGET == csoc ]] || [ -f "$isoc_elf" ] || die "isoc ELF not found: $isoc_elf"
	[[ $TARGET == isoc ]] || [ -f "$csoc_elf" ] || die "csoc ELF not found: $csoc_elf"

	say "code.mem: generate_codemem.sh --target $TARGET"
	if [ "$TARGET" = isoc_csoc ]; then
		bash "$SIM_SCRIPTS_DIR/generate_codemem.sh" --target "$TARGET" --isoc-appln "$isoc_elf" --csoc-appln "$csoc_elf" || die "code.mem generation failed"
	else
		bash "$SIM_SCRIPTS_DIR/generate_codemem.sh" --program "$program" --target "$TARGET" || die "code.mem generation failed"
	fi

	local ulog=uart0_log; [ "$TARGET" = csoc ] && ulog=uart1_log
	local d; d=$(new_session "$SIM_LOGS" sim)
	status "$d" "SESSION: batch start (program $program, target $TARGET, plusargs '$SIM_ARGS_SEL', limit ${timeout}s, stop on '$dostop')"
	say "batch run: logs in $d   (UART: $ulog, limit ${timeout}s)"
	rm -f "$BIN_DIR/uart0_log" "$BIN_DIR/uart1_log"
	# shellcheck disable=SC2086
	(cd "$BIN_DIR" && exec -a "$SIM_TAG" ./out $SIM_ARGS_SEL) > "$d/sim.log" 2>&1 &
	local t0 now v fr reason="" last=0; t0=$(date +%s)
	sleep 2
	while sim_alive; do
		now=$(date +%s); v=$(size_gb "$VCD"); fr=$(free_gb)
		if [ $((now - last)) -ge 30 ]; then status "$d" "BATCH: $((now - t0)) s, VCD ${v} GB, free ${fr} GB"; say "$((now - t0)) s  VCD ${v} GB  free ${fr} GB"; last=$now; fi
		if [ -f "$BIN_DIR/$ulog" ] && grep -aqE -- "$dostop" "$BIN_DIR/$ulog"; then sleep 2; reason="'$dostop' seen on $ulog"; break; fi
		[ $((now - t0)) -ge "$timeout" ] && { reason="time limit ${timeout}s"; break; }
		[ "$v" -ge "$VCD_LIMIT_GB" ] && { reason="VCD reached ${v} GB"; break; }
		[ "$fr" -lt "$MIN_FREE_RUN_GB" ] && { reason="free disk ${fr} GB"; break; }
		sleep 2
	done
	if [ -n "$reason" ]; then stop_sim "$d" "$reason"; else status "$d" "BATCH: sim exited on its own"; fi
	local u; for u in uart0_log uart1_log; do [ -f "$BIN_DIR/$u" ] && cp "$BIN_DIR/$u" "$d/${u%_log}.log"; done
	collect_dumps "$d"
	echo "-------- $ulog --------"; cat "$BIN_DIR/$ulog" 2>/dev/null; echo "------------------------"
	status "$d" "BATCH: done ($reason)"

	if [ $dosave = 1 ]; then
		local args=(--program "$program" --target "$TARGET"); [ -n "$tag" ] && args+=(--name "$tag"); [ $force = 1 ] && args+=(--force)
		bash "$SIM_SCRIPTS_DIR/save_sim.sh" "${args[@]}" || die "save_sim.sh failed"
		local res=$SIM_RESULTS/${TARGET}_sim/$program${tag:+_$tag}
		[ $keepmem = 0 ] && { rm -f "$res/bin/code.mem" "$res/bin/isoc.mem" "$res/bin/csoc.mem" "$res/bin/out"; say "big files left out of the saved folder"; }
		mkdir -p "$res/session" && find "$d" -maxdepth 1 -type f ! -name vlt_dump.vcd ! -name '*rtl*' -exec cp -p {} "$res/session/" \;
		[ -f "$d/vlt_dump.vcd" ] && echo "$d/vlt_dump.vcd" > "$res/session/VCD_LOCATION.txt"
		status "$d" "BATCH: saved to $res"; say "saved: $res"
	fi
}

# ---- 3. stop ----
do_stop() {
	local d; d=$(cat "/tmp/bringup-sim-$USER.state" 2>/dev/null)
	if tmux has-session -t "$SESSION" 2>/dev/null; then
		tmux kill-session -t "$SESSION"; [ -d "$d" ] && status "$d" "SESSION: stopped"; say "stopped sim, OpenOCD, UART and GDB panes"
	else
		say "no '$SESSION' session running"
	fi
	pkill -f "^$SIM_TAG( |$)" 2>/dev/null
	pkill -f "^$SIM_OPENOCD -f $SIM_OCD_CFG" 2>/dev/null
	sleep 1
	local p; for p in $RBB_PORT 3333 3334; do port_up "$p" && say "WARNING: port $p still in use (another process owns it)"; done
	if [ -d "$d" ] && { [ -f "$VCD" ] || compgen -G "$BIN_DIR/*rtl*.dump" >/dev/null; }; then collect_dumps "$d"; say "dumps moved to $d"; fi
	say "free disk space: menu 4 (clean bin/) removes the .mem files, dumps and the VCD"
}

# ---- 4. clean bin/ ----
do_clean() {
	sim_alive && die "the simulator is running - stop it first (menu 3)"
	ask_yes "delete code.mem, *.mem, RTL dumps, UART logs and the VCD in $BIN_DIR?" || return 0
	bash "$SIM_SCRIPTS_DIR/clean_bin.sh"
}

# ---- menu / dispatch ----
menu() {
	echo; echo "  SIM"
	echo "    1) Interactive run (tmux: SIM | OpenOCD | UART | GDB)"
	echo "    2) Headless batch (compile -> code.mem -> run -> log -> optional save)"
	echo "    3) Stop everything"
	echo "    4) Clean bin/ (delete the .mem files, dumps and VCD of earlier runs)"
	case "$(ask 'choose' 1)" in
		1) do_run ;; 2) do_batch ;; 3) do_stop ;; 4) do_clean ;; *) die "no valid choice" ;;
	esac
}

case "${1:-menu}" in
	menu)       menu ;;
	stop)       do_stop ;;
	_pane_sim)  pane_sim  "$2" "${3:-}" ;;
	_pane_ocd)  pane_ocd  "$2" ;;
	_pane_uart) pane_uart "$2" ;;
	_pane_gdb)  pane_gdb  "$2" ;;
	_guard)     guard     "$2" ;;
	-h|--help)  sed -n '4,11p' "$0" | sed 's/^# \{0,1\}//' ;;
	*)          die "unknown command $1 (menu | stop)" ;;
esac
