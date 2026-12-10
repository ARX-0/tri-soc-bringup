#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# lib/sanity/gdb.sh - drive the GDB panes (tmux send-keys / capture-pane): halt, load, continue, read registers and tohost.
# Part of the sanity engine; sourced by lib/sanity/main.sh (never run on its own).

gdb_pane() { [ "$1" = 0 ] && echo "$G0" || echo "$G1"; }      # core number -> tmux pane id
gdb_send() { [ -n "$1" ] || return 0; tmux send-keys -t "$1" -l -- "$2"; tmux send-keys -t "$1" Enter; }   # empty pane = core not in this bitstream
gdb_idle() { tmux capture-pane -p -t "$1" 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -n 1 | grep -qE '^\(gdb\) *$'; }
gdb_wait() {  # gdb_wait <pane> <seconds>: until GDB shows its idle prompt again
	local i
	sleep 0.5
	for ((i = 0; i < $2 * 2; i++)); do gdb_idle "$1" && return 0; sleep 0.5; done
	return 1
}
gdb_asks() { tmux capture-pane -p -t "$1" 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -n 1 | grep -q '(y or n)'; }
gdb_halt() {  # stop a running core (Ctrl-C), no-op when GDB is already at its prompt (or the core does not exist)
	[ -n "$1" ] || return 0
	gdb_idle "$1" && return 0
	gdb_asks "$1" && { gdb_send "$1" "n"; gdb_wait "$1" 15 && return 0; }
	tmux send-keys -t "$1" C-c
	gdb_wait "$1" 15 && return 0
	gdb_asks "$1" && { gdb_send "$1" "n"; gdb_wait "$1" 15 && return 0; }
	return 1
}
gdb_load() {  # gdb_load <pane> <elf on the FPGA PC>: file + load; fails when GDB reports an error
	local p=$1 elf=$2
	[ -n "$p" ] || return 1
	gdb_halt "$p" || return 1
	tmux send-keys -t "$p" C-l; sleep 0.3                    # clear the screen so only this command's output is checked
	gdb_send "$p" "file '$elf'"; gdb_wait "$p" 30 || return 1
	gdb_send "$p" "load";        gdb_wait "$p" 180 || return 1
	! tmux capture-pane -p -t "$p" | grep -qE 'Load failed|Cannot access memory|Memory access error|No such file|not in executable format|Remote communication error|Ignoring packet error|Remote connection closed|You can.t do that|while the target is running|^Error'
}
gdb_cont() { [ -n "$1" ] || return 0; gdb_send "$1" "continue"; }

# ---- tohost rule: riscv-tests style binaries finish in write_tohost and leave their result in the tohost word ----
tohost_read() {  # tohost_read <pane>: hex value, 'nosym' when the ELF has no tohost, '' when unreadable
	local out
	tmux send-keys -t "$1" C-l; sleep 0.3
	gdb_send "$1" "p/x *(unsigned long *)&tohost"; gdb_wait "$1" 10
	out=$(tmux capture-pane -p -t "$1")
	if grep -q 'No symbol' <<<"$out"; then echo nosym; return; fi
	grep -oE '\$[0-9]+ = 0x[0-9a-fA-F]+' <<<"$out" | tail -n 1 | sed 's/.*= //'
}
# Per-core tohost state, suffix = core number: TH_W want, TH_V value read, TH_PC where the core was,
# TH_BYP hart-id bypass note, TH_NS "never started" note. th <name> <core> prints one (false when empty).
th() { local v="$1$2"; printf '%s' "${!v}"; [ -n "${!v}" ]; }
TH_W0=""; TH_W1=""; TH_V0=""; TH_V1=""; TH_PC0=""; TH_PC1=""; TH_BYP0=""; TH_BYP1=""; TH_NS0=""; TH_NS1=""; N_BYPASS=0
gdb_pc_insn() {  # gdb_pc_insn <pane>: "0x<pc> <sym+off>: <instruction>" of the halted core ('' when unreadable)
	local out
	tmux send-keys -t "$1" C-l; sleep 0.3
	# shellcheck disable=SC2016  # GDB syntax, not shell
	gdb_send "$1" 'x/i $pc'; gdb_wait "$1" 10
	out=$(tmux capture-pane -p -t "$1" | grep -m1 -E '^=> 0x')
	out=${out#=> }; printf '%s' "${out//$'\t'/ }" | tr -s ' '
}
gdb_reg() {  # gdb_reg <pane> <reg>: hex value
	tmux send-keys -t "$1" C-l; sleep 0.3
	gdb_send "$1" "p/x \$$2"; gdb_wait "$1" 10
	tmux capture-pane -p -t "$1" | grep -oE '\$[0-9]+ = 0x[0-9a-fA-F]+' | tail -n 1 | sed 's/.*= //'
}
hartid_spin() {  # hartid_spin "<pc> <sym>: <insn>": true for 'bne a0,t0,<its own address>' (riscv-tests multicore check)
	[[ $1 =~ ^(0x[0-9a-fA-F]+)[^:]*:\ bne\ a0,t0,(0x[0-9a-fA-F]+) ]] && [ $(( BASH_REMATCH[1] )) -eq $(( BASH_REMATCH[2] )) ]
}
tohost_wait() {  # tohost_wait <seconds>: stop the tohost cores every TOHOST_POLL s and read tohost until written; 2 = stopped by key
	local secs=$1 t=0 c p v rc done_all
	while :; do
		waitfor "$TOHOST_POLL"; rc=$?; [ $rc = 2 ] && return 2
		t=$((t + TOHOST_POLL)); done_all=1
		for c in 0 1; do
			th TH_W "$c" >/dev/null || continue
			p=$(gdb_pane "$c"); gdb_halt "$p"
			local pci a0 t0; pci=$(gdb_pc_insn "$p"); printf -v "TH_PC$c" '%s' "$pci"
			if hartid_spin "$pci"; then                       # the binary waits for another hart id and will never start
				if ! th TH_BYP "$c" >/dev/null; then
					a0=$(gdb_reg "$p" a0); t0=$(gdb_reg "$p" t0)
					# shellcheck disable=SC2016  # GDB syntax, not shell
					gdb_send "$p" 'set $a0 = $t0'; gdb_wait "$p" 10
					printf -v "TH_BYP$c" '%s' "binary waits for mhartid ${t0:-?}, this core is ${a0:-?}"
					N_BYPASS=$((N_BYPASS + 1))
					status "$SD" "SANITY: ${WLABEL:-test}: hart-id check bypassed by GDB (binary waits for mhartid ${t0:-?}, core is ${a0:-?})"
					say "  hart-id check bypassed (binary waits for mhartid ${t0:-?}, this core is ${a0:-?})"
				else
					printf -v "TH_NS$c" '%s' "$pci"; continue      # still spinning after the bypass: give up on this core
				fi
			fi
			v=$(tohost_read "$p"); printf -v "TH_V$c" '%s' "$v"
			if [ -z "$v" ] || [ "$v" = nosym ] || [ $((v)) -ne 0 ]; then continue; fi
			done_all=0
			[ "$t" -lt "$secs" ] && gdb_cont "$p"
		done
		[ $done_all = 1 ] || [ "$t" -ge "$secs" ] && return 0
	done
}
tohost_verdict() {  # tohost_verdict <core>: sets TV_BAD (0/1/2=error) and TV_MSG
	local w v byp ns pc
	w=$(th TH_W "$1"); v=$(th TH_V "$1"); byp=$(th TH_BYP "$1"); ns=$(th TH_NS "$1"); pc=$(th TH_PC "$1")
	TV_BAD=0; TV_MSG="tohost=$v"
	if [ -n "$ns" ]; then TV_BAD=2; TV_MSG="never started: still waiting for its hart id at $ns after the GDB bypass ($byp)"
	elif [ "$v" = nosym ]; then TV_BAD=2; TV_MSG="no tohost symbol in this ELF"
	elif [ -z "$v" ]; then TV_BAD=2; TV_MSG="could not read tohost (see the GDB pane)"
	elif [ $((v)) -eq 0 ]; then TV_BAD=1; TV_MSG="tohost never written - core was at ${pc:-unknown}"
	elif [ $((v)) -ne "$w" ]; then TV_BAD=1; TV_MSG="tohost=$v (test case $(( v >> 1 )) failed)"; fi
	[ -n "$byp" ] && [ -z "$ns" ] && TV_MSG+=" (hart-id check bypassed by GDB: $byp)"
}


elf_entry() {  # elf_entry <elf on the FPGA PC>: 0x<entry> of an ELF64 file, '' when not ELF64
	local h
	h=$(target_sh "od -An -tx1 -N5 '$1' 2>/dev/null" | tr -d ' \r\n')
	[ "$h" = 7f454c4602 ] || return 0
	h=$(target_sh "od -An -tx8 -j24 -N8 '$1' 2>/dev/null" | tr -d ' \r\n')
	[[ $h =~ ^[0-9a-f]{16}$ ]] && printf '0x%x' "$((16#$h))"
}

same_hart_check() {  # both GDB ports on the same hart = a one-core bitstream run with a two-core profile: go C-Class only
	conly && return 0
	[ -n "$G0" ] && [ -n "$G1" ] || return 0
	local h0 h1
	h0=$(gdb_reg "$G0" mhartid); h1=$(gdb_reg "$G1" mhartid)
	[ -n "$h0" ] && [ -n "$h1" ] || return 0                  # unreadable: no verdict
	[ $((h0)) -eq $((h1)) ] || return 0
	record setup WARN "GDB :$GDB_PORT_I and :$GDB_PORT_C reach the same hart (mhartid $h0): this bitstream has ONE core. This session now runs C-Class only (CORES=c, profile unchanged) - next time pick a profile with CORES=c"
	CORES_PROFILE=$CORES; CORES=c; G0=""                     # later profile saves keep the profile's own CORES value
}

