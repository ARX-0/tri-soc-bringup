#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# lib/sanity/runners.sh - run one test: load ELFs, run the cores per test kind, wait, judge and record the verdict.
# Part of the sanity engine; sourced by lib/sanity/main.sh (never run on its own).

record() {  # record <name> <PASS|FAIL|ERROR|ABORTED|SKIPPED> <detail>
	printf '%-34s %-10s %s\n' "$1" "$2" "$3" | tee -a "$REPORT"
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


finish_judge() {  # finish_judge <name> <o0> <o1> <e0> <e1> <r0> <r1> [rules on both]: halt, take the slices, judge, record
	local name=$1 o0=$2 o1=$3 e0=$4 e1=$5 r0=$6 r1=$7 ra=${8:-} f0=$OUT/${1}_uart0.log f1=$OUT/${1}_uart1.log msg="" bad=0
	gdb_halt "$G0"; gdb_halt "$G1"; sleep 1
	cap_from uart1 "$o1" > "$f1"
	if conly; then f0=/dev/null; else cap_from uart0 "$o0" > "$f0"; fi      # C-only: one UART, kept once as _uart1.log
	if [ "$ABORT" = 1 ]; then record "$name" ABORTED "stopped from the keyboard (its UART text is in uart0_full.log / uart1_full.log)"; return; fi
	local hard=0 u0="UART0" u1="UART1"
	single_uart && { u0="UART"; u1="UART"; }
	if [ -n "$e0" ] && ! judge "$r0" "$f0"; then bad=1; [ "$JPROG" = 1 ] || hard=1; msg+="I-Class $u0: $JMSG  "; fi
	if [ -n "$e1" ] && ! judge "$r1" "$f1"; then bad=1; [ "$JPROG" = 1 ] || hard=1; msg+="C-Class $u1: $JMSG  "; fi
	if [ -n "$ra" ]; then
		if [ "$U0CAP" = "$U1CAP" ]; then cat "$f1" > "$OUT/.both"; else { cat "$f0"; echo; cat "$f1"; } > "$OUT/.both"; fi   # one UART: its text once
		judge "$ra" "$OUT/.both" || { bad=1; [ "$JPROG" = 1 ] || hard=1; msg+="$(single_uart && echo UART || echo 'BOTH UARTS'): $JMSG  "; }
	fi
	local c ok0="" ok1="" err=0
	[ -n "$e0" ] && ok0="I-Class $(brief "$f0" "$e0" "$r0")"; [ -n "$e1" ] && ok1="C-Class $(brief "$f1" "$e1" "$r1")"
	for c in 0 1; do
		th TH_W "$c" >/dev/null || continue
		tohost_verdict "$c"
		[ "$TV_BAD" = 0 ] || { bad=1; hard=1; msg+="$(cname "$c"): $TV_MSG  "; }
		[ "$TV_BAD" = 2 ] && err=1
		if [ "$c" = 0 ]; then ok0="I-Class $TV_MSG"; else ok1="C-Class $TV_MSG"; fi
	done
	if [ $err = 1 ]; then record "$name" ERROR "$msg$RETRY_NOTE${STOP_NOTE:-}"
	elif [ $bad = 1 ] && [ $hard = 0 ] && [ -n "${RUN_ELAPSED:-}" ] && [ "$RUN_ELAPSED" -lt $(( PROGRESS_MIN * 60 )) ]; then
		record "$name" INCOMPLETE "${msg}- not failed: the run was too short for this progress line (ran $(fmt_dur "$RUN_ELAPSED"), the first one needs about ${PROGRESS_MIN} min; run it longer)  $ok0${ok0:+${ok1:+  }}$ok1${STOP_NOTE:-}"
	elif [ $bad = 1 ]; then record "$name" FAIL "$msg$RETRY_NOTE${STOP_NOTE:-}"
	else record "$name" PASS "$ok0${ok0:+${ok1:+  }}$ok1$RETRY_NOTE${STOP_NOTE:-}"; fi
	RETRY_NOTE=""; TH_W0=""; TH_W1=""; TH_V0=""; TH_V1=""
}

load_both() {  # load_both <name> <e0> <e1>: returns 1 (and records ERROR) when a load fails
	[ -n "$2" ] && { gdb_load "$G0" "$2" || { record "$1" ERROR "load failed on the I-Class: ${2##*/} (see GDB I-Class :$GDB_PORT_I) - is the I-Class in this bitstream? A one-core bitstream needs a CORES=c profile"; return 1; }; }
	[ -n "$3" ] && { gdb_load "$G1" "$3" || { record "$1" ERROR "load failed on the C-Class: ${3##*/} (see GDB C-Class :$GDB_PORT_C)"; return 1; }; }
	return 0
}

RETRY_NOTE=""

run_pair() {  # run_pair <name> <e0|''> <e1|''> <rules0> <rules1> <seconds> [retry]: both cores at once
	local name=$1 e0=$2 e1=$3 r0=$4 r1=$5 secs=$6 retry=${7:-0} o0 o1 rc s0 s1
	ABORT=0; RETRY_NOTE=""; [ "$retry" = 1 ] && RETRY_NOTE=" (after 1 retry)"
	load_both "$name" "$e0" "$e1" || { gdb_halt "$G0"; gdb_halt "$G1"; return; }
	o0=$(cap_size uart0); o1=$(cap_size uart1)
	PD_O0=$o0; PD_O1=$o1; PD_R0=$r0; PD_R1=$r1; PD_E0=$e0; PD_E1=$e1
	[ -n "$e0" ] && gdb_cont "$G0"; [ -n "$e1" ] && gdb_cont "$G1"
	QD_LAST=-1; QD_T=0; WLABEL=$name
	TH_W0=""; TH_W1=""; TH_V0=""; TH_V1=""; TH_PC0=""; TH_PC1=""; TH_BYP0=""; TH_BYP1=""; TH_NS0=""; TH_NS1=""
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
	local b
	b=$(( $(cap_size uart0) - ST_O0 ))
	if single_uart; then
		printf '   P:%s F:%s  %s KB  (s = stop and judge)' "$(rcount "$U0CAP" "$ST_O0" '^P$')" "$(rcount "$U0CAP" "$ST_O0" '^(F|FA:)')" "$(( b / 1024 ))"
	else
		printf '   UART0 P:%s F:%s   UART1 P:%s F:%s  (s = stop and judge)' "$(rcount "$U0CAP" "$ST_O0" '^P$')" "$(rcount "$U0CAP" "$ST_O0" '^(F|FA:)')" \
			"$(rcount "$U1CAP" "$ST_O1" '^P$')" "$(rcount "$U1CAP" "$ST_O1" '^(F|FA:)')"
	fi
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
	ST_O0=$o0; ST_O1=$o1; ST_T0=$t0; PROG_FN=stress_counts; CKPT_FN=stress_ckpt; CK_uart0=""; CK_uart1=""
	: > "$OUT/${name}_uart0_live.log"; single_uart || : > "$OUT/${name}_uart1_live.log"
	[ "$secs" = 0 ] && say "$name runs until you stop it: s = stop and judge this test, q = stop the run, Ctrl-b Q = stop everything (all judged and saved)"
	if [ -n "$e0" ]; then gdb_cont "$G0"; waitfor "$ST_FIRST" || rc=$?; fi   # I-Class alone (skipped when there is no I-Class ELF)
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
	RUN_ELAPSED=$(( $(date +%s) - t0 ))
	finish_judge "$name" "$o0" "$o1" "$e0" "$e1" "$r0" "$r1" "$ra"
	STOP_NOTE=""; RUN_ELAPSED=""
}

run_batch() {  # run_batch <id> <base> <folder core0> <folder core1> <rules0> <rules1> <per-binary seconds>
	# every binary runs alone on its own core: core-0 folder first (UART0 judged), then the core-1 folder (UART1 judged)
	local id=$1 base=$2 d0=$3 d1=$4 r0=$5 r1=$6 secs=$7 c d list n any=0
	PAIR_EARLY=quiet_done
	for c in 0 1; do
		d=$d0; [ "$c" = 1 ] && d=$d1
		[ -n "$d" ] || continue
		list=$(target_sh "cd '$base/$d' 2>/dev/null && ls -1 $BATCH_GLOB 2>/dev/null")
		[ -n "$list" ] || { record "$id" ERROR "no $BATCH_GLOB files in $base/$d"; continue; }
		any=1
		while IFS= read -r n; do
			[ -n "$n" ] || continue
			if [ "$STOP_ALL" = 1 ]; then record "${id}_${n%.*}" SKIPPED "run stopped"; continue; fi
			if [ "$c" = 0 ]; then run_pair "${id}_${n%.*}" "$base/$d/$n" "" "$r0" "" "$secs"
			else                 run_pair "${id}_${n%.*}" "" "$base/$d/$n" "" "$r1" "$secs"; fi
		done <<<"$list"
	done
	PAIR_EARLY=""
	[ $any = 1 ] || [ -n "$d0$d1" ] || record "$id" ERROR "no binary folders named in the tests file"
}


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

# kind auto: the core comes from the ELF header's entry address (only the 8-byte e_entry field is read, nothing else)

run_auto() {  # run_auto <index> <folder on the FPGA PC>: one ELF, run alone on the core its entry address belongs to
	local i=$1 base=$2 id=${T_ID[$1]} elf ent c
	elf="$base/${T_E0[i]}"
	elf_ok "$elf" || { record "$id" ERROR "ELF not found on the FPGA PC: $elf"; return; }
	ent=$(elf_entry "$elf")
	if [[ $ent =~ $CORE0_ENTRY_RX ]]; then c=0
	elif [[ $ent =~ $CORE1_ENTRY_RX ]]; then c=1
	elif [ -z "$ent" ]; then record "$id" ERROR "${elf##*/} is not a 64-bit ELF file (entry address unreadable)"; return
	else record "$id" ERROR "entry address $ent is in neither core's range (CORE0_ENTRY_RX / CORE1_ENTRY_RX in the tests file)"; return; fi
	echo "  note: $id: ELF entry $ent -> $(cname "$c")" >> "$REPORT"
	say "$id: entry $ent -> $(cname "$c")"
	if [ "$c" = 0 ] && conly; then record "$id-I-Class" SKIPPED "built for the I-Class (entry $ent); this bitstream is C-Class only"; return; fi
	if [ "$c" = 0 ]; then run_pair "$id-I-Class" "$elf" "" "${T_R0[i]}" "" "${T_SECS[i]}"
	else                  run_pair "$id-C-Class" "" "$elf" "" "${T_R0[i]}" "${T_SECS[i]}"; fi
}

run_test() {  # run_test <index in the T_ arrays>
	local i=$1 id=${T_ID[i]} base e0="" e1="" p
	CUR_TEST=$id
	base="$SANITY_DIR/${T_DIR[i]}"
	echo; say "=== $id - ${T_TITLE[i]} ==="
	if [ "${T_KIND[i]}" = batch ]; then run_batch "$id" "$SANITY_DIR/${T_DIR[i]}" "${T_E0[i]}" "${T_E1[i]}" "${T_R0[i]}" "${T_R1[i]}" "${T_SECS[i]}"; return; fi
	if [ "${T_KIND[i]}" = auto ]; then run_auto "$i" "$base"; return; fi
	[ -n "${T_E0[i]}" ] && ! conly && e0="$base/${T_E0[i]}"      # CORES=c: the I-Class ELF is ignored
	[ -n "${T_E1[i]}" ] && e1="$base/${T_E1[i]}"
	if [ -z "$e0$e1" ]; then record "$id" SKIPPED "no ELF named in the tests file"; return; fi
	for p in "$e0" "$e1"; do
		[ -z "$p" ] || elf_ok "$p" || { record "$id" ERROR "ELF not found on the FPGA PC: $p"; return; }
	done
	case ${T_KIND[i]} in
		both)   if single_uart; then
		            [ -n "${T_RA[i]}" ] && say "$id: rules on both UARTs together are skipped in single-UART mode"
		            run_seq "$id" "$e0" "$e1" "${T_R0[i]}" "${T_R1[i]}" "${T_SECS[i]}"
		        else PAIR_RA=${T_RA[i]}; run_pair "$id" "$e0" "$e1" "${T_R0[i]}" "${T_R1[i]}" "${T_SECS[i]}"; PAIR_RA=""; fi ;;
		stress) if conly; then echo "  note: C-Class only (CORES=c) - the C-Class runs alone for the whole time; not comparable 1:1 with the dual-core stress" >> "$REPORT"
		        else single_uart && echo "  note: single UART - the stress rules count lines from both cores" >> "$REPORT"; fi
		        run_stress "$id" "$e0" "$e1" "${T_R0[i]}" "${T_R1[i]}" "${STRESS_RUN_SECS:-${T_SECS[i]}}" "${T_RA[i]}" ;;
		*)      record "$id" ERROR "unknown test kind '${T_KIND[i]}' (both | stress | batch | auto)" ;;
	esac
}

link_ok() { [ "${REMOTE:-0}" = 0 ] || [ -S "$SOCK" ]; }   # a remote run never falls back to running things on this PC
