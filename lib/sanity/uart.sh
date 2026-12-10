#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# lib/sanity/uart.sh - UART side: the serial captures, the port check and the UART AUTO search.
# Part of the sanity engine; sourced by lib/sanity/main.sh (never run on its own).

# capture files: cap0.cap reads the port picked as UART0, cap1.cap the other one. U0CAP/U1CAP say which file really holds
# UART0 (I-Class) / UART1 (C-Class) - the port check swaps them when the ports were picked the wrong way round.
U0CAP=cap0; U1CAP=cap1
capf() { if [ "$1" = uart0 ]; then echo "$U0CAP"; else echo "$U1CAP"; fi; }
fsize() {  # fsize <capture file name>: bytes so far; an ssh hiccup is retried, then counts as 0
	local n
	for _ in 1 2 3; do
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
single_uart() { [ "${UART_MODE:-dual}" = single ] || [ "$UART0" = "$UART1" ]; }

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
	target_sh "$(pidfile_kill_sh 'cap_*.pid')" 2>/dev/null
	sleep 1
}

# ---- AUTO: which port is UART0 (I-Class) / UART1 (C-Class), and at which baud ----
# A background sweep: every port is read at once, baud by baud. In each baud step the I-Class runs its beacon program alone,
# then the C-Class runs its own (the two may print the same text, so they never run together). No UART TX register is written
# (a store to an unreachable UART can hang a core). Beacons: SCAN_ELF0 / SCAN_ELF1 from the tests file, else the ELFs of the
# first 'both' test. The sanity window shows a live per-port table; the result goes to the profile and the menu opens.
scan_elfs() {  # -> SE0 SE1 (full paths on the FPGA PC, empty when none)
	local i
	SE0=${SCAN_ELF0:+$SANITY_DIR/$SCAN_ELF0}; SE1=${SCAN_ELF1:+$SANITY_DIR/$SCAN_ELF1}
	for i in "${!T_ID[@]}"; do
		[ "${T_KIND[i]}" = both ] || continue
		[ -z "$SE0" ] && [ -n "${T_E0[i]}" ] && ! conly && SE0="$SANITY_DIR/${T_DIR[i]}/${T_E0[i]}"
		[ -z "$SE1" ] && [ -n "${T_E1[i]}" ] && SE1="$SANITY_DIR/${T_DIR[i]}/${T_E1[i]}"
	done
	conly && SE0=""
}
scan_start() {  # scan_start <tag> <baud>: one reader per port -> scan_<tag>_<k>.cap
	local k
	for k in "${!SPORTS[@]}"; do
		target_bg "echo \$\$ > $RDIR/scan_$k.pid; ${ASKPASS_ENV}exec sudo $SUDO_A sh -c 'stty -F ${SPORTS[k]} $2 raw -echo -hupcl cs8 -parenb -cstopb -crtscts clocal && exec cat ${SPORTS[k]}' > '$RLOG/sanity/scan_$1_$k.cap' 2>/dev/null"
	done
	sleep 1
}
scan_stop() { target_sh "$(pidfile_kill_sh 'scan_*.pid')" 2>/dev/null; }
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
		if [ -z "$k" ] || [ "${b:-0}" -lt 4 ] || [ -z "$w" ]; then continue; fi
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
	elif [ -n "$cp" ] && conly; then                         # single-core bitstream: the C-Class port is all there is
		UART0=$cp; UART1=$cp; BAUD=$cb; PORTS_OK=1; UART_MODE=single; : > "$SD/.single_uart"
		record portcheck AUTO "C-Class only: UART $cp @$cb (sanity/uart_scan.txt)"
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
	if conly; then                                            # needs the I-Class GDB; the C-Class TX register is not writable
		record portcheck NOTE "C-Class only (CORES=c): no port check - UART $UART1 @$BAUD from the profile; u = AUTO search with the C-Class hello"
		PORTS_OK=1; profile_save "$PROFILE"; return
	fi
	say "port check: GDB :$GDB_PORT_I writes '$t0' to UART0 ($UART0_TX), GDB :$GDB_PORT_C writes '$t1' to UART1 ($UART1_TX)"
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
	local l0="UART0 | I-Class | $UART0 @$BAUD (live)" l1="UART1 | C-Class | $UART1 @$BAUD (live)"
	conly && { l0="UART | C-Class only | $UART1 @$BAUD (live)"; l1="(same UART - C-Class only)"; }
	if [ "$U0CAP" = cap1 ]; then local t=$l0; l0=$l1; l1=$t; fi
	[ -n "${U0PANE:-}" ] && tmux set-option -p -t "$U0PANE" @name "$l0" 2>/dev/null
	[ -n "${U1PANE:-}" ] && tmux set-option -p -t "$U1PANE" @name "$l1" 2>/dev/null
	return 0
}

