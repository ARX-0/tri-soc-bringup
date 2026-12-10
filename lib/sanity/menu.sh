#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# lib/sanity/menu.sh - the engine: setup checks, the test menu, runs, the report and the exit.
# Part of the sanity engine; sourced by lib/sanity/main.sh (never run on its own).

CLEANED=0
engine_cleanup() {  # stop the serial captures (and nothing else; Exit runs the full stop)
	[ "$CLEANED" = 1 ] && return 0
	CLEANED=1
	trap - EXIT HUP TERM
	link_ok && target_sh "$(pidfile_kill_sh 'cap_*.pid')" 2>/dev/null
	rm -f "$OUT/.poll0" "$OUT/.poll1" "$OUT/.both" "$OUT/run.env"
}

save_full() { cap_from uart0 0 > "$OUT/uart0_full.log" 2>/dev/null; cap_from uart1 0 > "$OUT/uart1_full.log" 2>/dev/null; }

setup_failed() {  # setup_failed <reason>: record a setup ERROR, wait for Enter, close the whole session
	record setup ERROR "$1"
	read -r -p "  press Enter to close everything " _ || true
	exit_all
}

exit_all() {  # EXIT: save, stop the captures, then the full stop of the session (OpenOCD, GDBs, tmux, ssh)
	save_full
	engine_cleanup
	status "$SD" "SANITY: exit - closing the whole session"
	say "closing OpenOCD, both GDBs, tmux and the ssh link; logs are saved in $SD"
	setsid bash "$ROOT/lib/fpga.sh" stop </dev/null >/dev/null 2>&1 &
	sleep "${EXIT_WAIT:-60}"                                  # the stop ends this pane long before
	exit 0
}

show_menu() {
	local i
	echo
	echo "  ==================================== SANITY TESTS ===================================="
	if conly; then
		printf '  C-CLASS ONLY (GDB :%s) | UART %s @%s | tests %s | I-Class ELFs in the tests file are ignored\n' "$GDB_PORT_C" "$UART1" "$BAUD" "${TESTS_FILE##*/}"
	elif single_uart; then
		printf '  ONE UART %s @%s (I-Class + C-Class) | tests %s | both-core tests run %s | ports %s\n' "$UART0" "$BAUD" "${TESTS_FILE##*/}" \
			"$(for c in $SEQ_ORDER; do printf '%s ' "$(cname "$c")"; done | sed 's/ $//; s/ / then /')" "$([ "$PORTS_OK" = 1 ] && echo checked || echo 'NOT checked')"
	else
		printf '  UART0 = I-Class (GDB :%s) = %s     UART1 = C-Class (GDB :%s) = %s     @%s | tests %s | ports %s\n' \
			"$GDB_PORT_I" "$UART0" "$GDB_PORT_C" "$UART1" "$BAUD" "${TESTS_FILE##*/}" "$([ "$PORTS_OK" = 1 ] && echo checked || echo 'NOT checked')"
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
		[ "$STRESS_RUN_SECS" -gt 0 ] && [ "$STRESS_RUN_SECS" -lt $(( PROGRESS_MIN * 60 )) ] && \
			echo "  note: the first progress line (P) needs about $PROGRESS_MIN min - a shorter stress run is judged INCOMPLETE, not PASS/FAIL"
	fi
	{ echo; echo "== run $RUN_NO  $(date '+%F %T')  ($how): $(for i in "${ids[@]}"; do printf '%s ' "${T_ID[i]}"; done)$([ -n "$STRESS_RUN_SECS" ] && { [ "$STRESS_RUN_SECS" = 0 ] && echo '  [stress: until stopped]' || echo "  [stress: $((STRESS_RUN_SECS / 60)) min]"; })"; } >> "$REPORT"
	: > "$SD/.test_running"
	status "$SD" "SANITY: run $RUN_NO start ($how)"
	[ "$PORTS_OK" = 1 ] || port_check
	local cap_t0; cap_t0=$(cap_size uart1); N_BYPASS=0
	for i in "${ids[@]}"; do
		id=${T_ID[i]}
		if [ "$STOP_ALL" = 1 ]; then record "$id" SKIPPED "run stopped"
		elif ! link_ok; then record "$id" ERROR "ssh link to the FPGA PC is gone"; STOP_ALL=1
		else run_test "$i"; CUR_TEST=""; fi
	done
	save_full
	if [ "$N_BYPASS" -gt 0 ]; then
		local nb="note: $N_BYPASS binary(ies) wait for a different mhartid in reset_vector (built for another hart); GDB bypassed the check so the tests could run. Rebuild them for this core's hart id for a clean result."
		echo "  $nb" >> "$REPORT"; say "$nb"
	fi
	if conly && [ "$N_FAIL" -gt 0 ] && [ "$(cap_size uart1)" = "$cap_t0" ]; then   # C-only bitstream and not one byte on the UART
		local nt="note: no UART output at all on $UART1 @$BAUD during this run. Check the port/baud (u = AUTO search). If the port is right, the C-Class ELFs may need a rebuild for this bitstream (its hart id or UART may differ from the dual-core SoC)."
		echo "  $nt" >> "$REPORT"; say "$nt"
	fi
	echo "-- run $RUN_NO result: $N_PASS passed, $N_FAIL failed/error, $N_OTHER skipped/aborted/incomplete" >> "$REPORT"
	rm -f "$SD/.test_running"; [ -f "$SD/.stop_req" ] && : > "$SD/.judged"      # Ctrl-b Q waits for this before it tears down
	status "$SD" "SANITY: run $RUN_NO done - $N_PASS passed, $N_FAIL failed/error, $N_OTHER skipped/aborted/incomplete"
	echo; say "run $RUN_NO: $N_PASS passed, $N_FAIL failed/error, $N_OTHER skipped/aborted/incomplete   report: $REPORT"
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
	# run.env (written by the launcher), the tests file, the pane ids (OCD G0 G1 HAVE_ASKPASS)
	# shellcheck disable=SC1090
	. "$1"
	# shellcheck disable=SC1090
	. "$TESTS_FILE"
	# shellcheck disable=SC1090
	. "$PANES"
	profile_load "$PROFILE"
	ASKPASS_ENV=""; SUDO_A=""
	[ "${HAVE_ASKPASS:-0}" = 1 ] && { ASKPASS_ENV="SUDO_ASKPASS=$RDIR/askpass "; SUDO_A="-A"; }
	OUT=$SD/sanity; REPORT=$OUT/report.txt; touch "$REPORT"
	N_PASS=0; N_FAIL=0; N_OTHER=0; STOP_ALL=0; ABORT=0; RUN_NO=0; CUR_TEST=""
	[ "${REMOTE:-0}" = 1 ] && FORCE_REMOTE=1                 # never run on this PC by accident if the socket disappears
	trap engine_cleanup EXIT
	trap '[ -n "$CUR_TEST" ] && record "$CUR_TEST" ABORTED "session or sanity window closed while it ran"; engine_cleanup; exit 1' HUP TERM
	trap 'STOP_ALL=1' INT
	if conly; then status "$SD" "SANITY: start - C-Class only, UART $UART1 @ $BAUD, tests ${TESTS_FILE##*/}, profile $(basename "$PROFILE" .mc)"
	else status "$SD" "SANITY: start - UART0 (I-Class) $UART0, UART1 (C-Class) $UART1 @ $BAUD, ${UART_MODE:-dual} UART, tests ${TESTS_FILE##*/}, profile $(basename "$PROFILE" .mc)"; fi
	single_uart && : > "$SD/.single_uart"

	if [ "${STANDALONE:-0}" = 1 ]; then
		# the debug session's logging relays still read the same ttys; a second reader would split the bytes with the sanity capture
		target_sh "$(pidfile_kill_sh 'relay_*.pid')" 2>/dev/null
		local n; n=$(close_gtkterm)
		if [ "${n:-0}" -gt 0 ]; then
			echo "  $n gtkterm window(s) still hold the serial ports. Close them by hand, then press Enter."
			read -r _ || true
		fi
	fi

	local p i ok
	for p in "$G0" "$G1"; do
		[ -n "$p" ] || continue                                  # no I-Class GDB on a single-core bitstream
		ok=0
		for ((i = 0; i < 90; i++)); do                           # GDB starts only once OpenOCD listens; stop early if OpenOCD failed
			gdb_idle "$p" && { ok=1; break; }
			[ -f "$SD/.ocd_fail" ] && break
			sleep 1
		done
		if [ $ok = 0 ] && [ -f "$SD/.ocd_fail" ]; then
			setup_failed "OpenOCD stopped: $(cat "$SD/.ocd_fail")"
		fi
		# only a real GDB that is busy gets a Ctrl-C; a pane still waiting for the port is left alone
		[ $ok = 1 ] || { tmux capture-pane -p -t "$p" | grep -q 'localhost:333[34]' && gdb_halt "$p" && ok=1; }
		[ $ok = 1 ] || setup_failed "GDB pane $p never reached its (gdb) prompt - see the OpenOCD pane and gdb_cpu*.log"
		tmux send-keys -t "$p" C-l; sleep 0.3
		gdb_send "$p" "info program"; gdb_wait "$p" 10
		if tmux capture-pane -p -t "$p" | grep -q "not being run"; then
			setup_failed "GDB pane $p is not connected to OpenOCD (target remote failed?)"
		fi
		gdb_send "$p" "set confirm off"; gdb_wait "$p" 5
		gdb_send "$p" "set pagination off"; gdb_wait "$p" 5
		gdb_send "$p" "set height 0"; gdb_wait "$p" 5
	done

	same_hart_check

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

