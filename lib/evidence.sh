#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck disable=SC2015,SC2016,SC2034,SC2128,SC2178  # A&&B||C on pure tests, remote quoting, namerefs (local -n)
#
# lib/evidence.sh - "core will not halt" evidence for the RTL designer (./bringup.sh -> 4, i.e. fpga.sh --evidence).
# Functions only; sourced by lib/fpga.sh after login, sudo, tool check, session folder and the start-up cleanup.
#
# Runs lib/evidence.tcl (raw debug-module accesses, read-only system-bus reads) on the image under test and,
# optionally, on a known-good baseline image; decodes the registers; writes evidence/summary.md and zips it all.
# You program each image yourself; bringup records which file (size, date, md5) was on the board.
#
# Inputs: profile keys EV_IMG_TEST / EV_IMG_BASE (image paths on the FPGA PC);
#         EV_ADDRS (env, optional) = addresses for the read-only system-bus reads, default 0x1000.
# Output: <session>/evidence/{test,baseline}/  raw OpenOCD logs,  evidence/summary.md,  <session>/evidence_<date>.zip

EV_TCL_LOCAL="$ROOT/lib/evidence.tcl"
# Notes for readers: ev_parse / ev_verdicts take the NAME of an associative array (local -n), which is why the
# decoders index V[...] directly. Values may be 0x..., decimal, empty or ERROR:<text>; decoders pass non-numbers through.

# ---- minimal OpenOCD config: adapter + JTAG tap from the real config, one target, no servers ----
ev_base_cfg() {  # ev_base_cfg < original cfg > base cfg   (exit 3: no 'jtag newtap' line)
	awk '
	/^[ \t]*(adapter|interface|transport|jlink|ftdi|remote_bitbang[a-z_]*|jtag_vpi[a-z_]*|cmsis_dap[a-z_]*|reset_config|bindto)([ \t]|$)/ { print; next }
	/^[ \t]*set[ \t]+_CHIPNAME[ \t]/ { print; next }
	/^[ \t]*jtag[ \t]+newtap[ \t]/ { if (!chain) chain = $3 "." $4; print; next }
	END {
		if (!chain) exit 3
		print "gdb_port disabled"; print "telnet_port disabled"; print "tcl_port disabled"
		print "target create ev.cpu riscv -chain-position " chain " -coreid 0"
	}'
}

# ---- decoding (values may be 0x... or decimal; empty / ERROR: stay as they are) ----
isnum() { [[ $1 =~ ^(0x[0-9a-fA-F]+|[0-9]+)$ ]]; }
bit()   { echo $(( ($1 >> $2) & 1 )); }
hex()   { isnum "$1" && printf '0x%08x' $(( $1 )) || printf '%s' "${1:-n/a}"; }
dec_dmstatus() {
	isnum "$1" || { echo "${1:-n/a}"; return; }
	local v=$(( $1 ))
	printf 'halted:%s running:%s nonexistent:%s unavail:%s resumeack:%s havereset:%s | impebreak:%d hasresethaltreq:%d auth:%d ver:%d' \
		"$( [ "$(bit $v 9)" = 1 ] && echo ALL || { [ "$(bit $v 8)" = 1 ] && echo any || echo no; })" \
		"$( [ "$(bit $v 11)" = 1 ] && echo ALL || { [ "$(bit $v 10)" = 1 ] && echo any || echo no; })" \
		"$( [ "$(bit $v 15)" = 1 ] && echo ALL || { [ "$(bit $v 14)" = 1 ] && echo any || echo no; })" \
		"$( [ "$(bit $v 13)" = 1 ] && echo ALL || { [ "$(bit $v 12)" = 1 ] && echo any || echo no; })" \
		"$( [ "$(bit $v 17)" = 1 ] && echo ALL || { [ "$(bit $v 16)" = 1 ] && echo any || echo no; })" \
		"$( [ "$(bit $v 19)" = 1 ] && echo ALL || { [ "$(bit $v 18)" = 1 ] && echo any || echo no; })" \
		"$(bit $v 22)" "$(bit $v 5)" "$(bit $v 7)" $(( v & 15 ))
}
dec_hartinfo() { isnum "$1" || { echo "${1:-n/a}"; return; }; local v=$(( $1 )); printf 'nscratch:%d dataaccess:%d datasize:%d dataaddr:0x%x' $(( (v >> 20) & 15 )) "$(bit $v 16)" $(( (v >> 12) & 15 )) $(( v & 4095 )); }
dec_abstractcs() { isnum "$1" || { echo "${1:-n/a}"; return; }; local v=$(( $1 )); printf 'progbufsize:%d busy:%d cmderr:%d datacount:%d' $(( (v >> 24) & 31 )) "$(bit $v 12)" $(( (v >> 8) & 7 )) $(( v & 15 )); }
dec_sbcs() { isnum "$1" || { echo "${1:-n/a}"; return; }; local v=$(( $1 )); printf 'sbversion:%d sbbusyerror:%d sbbusy:%d sberror:%d sbasize:%d access32:%d' $(( (v >> 29) & 7 )) "$(bit $v 22)" "$(bit $v 21)" $(( (v >> 12) & 7 )) $(( (v >> 5) & 127 )) "$(bit $v 2)"; }
hartsellen() { isnum "$1" || { echo "?"; return; }; local v=$(( $1 )) n=0 i; for ((i = 6; i <= 25; i++)); do n=$(( n + ((v >> i) & 1) )); done; echo $n; }
cmderr_txt() { case $1 in 0) echo "none (command ran)";; 1) echo busy;; 2) echo "not supported";; 3) echo exception;; 4) echo "halt/resume (hart not halted)";; 5) echo "bus error";; 7) echo other;; *) echo "$1";; esac; }

declare -A EVS EVB                                        # key -> value, single-core capture / baseline
ev_parse() {  # ev_parse <log> <assoc name>
	local -n A=$2; local k v
	while read -r _ k v; do A[$k]=$v; done < <(grep -a '^EV ' "$1" 2>/dev/null)
}
yn_halted() { isnum "$1" && { [ "$(bit $(( $1 )) 9)" = 1 ] && echo YES || echo NO; } || echo "n/a (${1:-no value})"; }

# ---- one capture on the FPGA PC: bitstream identity, env, 2 evidence runs, 1 verbose examine ----
# ---- the two images (programmed by you; bringup only records which file it was) ----
ev_img_info() {  # ev_img_info <path, ~ allowed> -> "path|size|mtime|md5" or "MISSING|path"
	local p=$1
	# shellcheck disable=SC2088,SC2016  # ~ / $HOME must expand on the FPGA PC, not here
	[[ $p == "~/"* ]] && p='$HOME/'"${p#\~/}"
	target_sh "f=\"$p\"; if [ -f \"\$f\" ]; then echo \"\$f|\$(stat -c %s \"\$f\")|\$(stat -c %y \"\$f\" | cut -c1-16)|\$(md5sum < \"\$f\" | cut -d' ' -f1)\"; else echo \"MISSING|\$f\"; fi" 2>/dev/null
}
ev_img_line() {  # ev_img_line <TEST|BASE> <path>
	local i; i=$(ev_img_info "$2")
	case $i in
		MISSING*|"") printf '    %-4s  NOT FOUND: %s\n' "$1" "${i#MISSING|}" ; return 1 ;;
		*) IFS='|' read -r f s m d <<<"$i"; printf '    %-4s  %-34s %6s MB  %s  md5 %s\n' "$1" "${f##*/}" "$(awk -v b="$s" 'BEGIN{printf "%.1f", b/1048576}')" "$m" "${d:0:12}…" ;;
	esac
}
ev_pick_img() {  # ev_pick_img <EV_IMG_TEST|EV_IMG_BASE> <title>: pick a .pdi/.bit under a folder on the FPGA PC; saved in the profile
	local -a L; local a dir
	read -e -r -p "  folder on the FPGA PC to search for .pdi / .bit images [~]: " dir || return 1
	[ -n "$dir" ] || dir="~"
	# shellcheck disable=SC2088,SC2016  # ~ / $HOME must expand on the FPGA PC, not here
	[[ $dir == "~"* ]] && dir='$HOME'"${dir#\~}"
	mapfile -t L < <(target_sh "find \"$dir\" -maxdepth 4 -type f \\( -name '*.pdi' -o -name '*.bit' \\) 2>/dev/null | sort")
	[ "${#L[@]}" -gt 0 ] || { say "no .pdi / .bit files under $dir on the FPGA PC - or set $1 in the profile by hand"; return 1; }
	echo "  $2 - images on the FPGA PC:"
	for a in "${!L[@]}"; do printf '    %2d) %s\n' $((a + 1)) "${L[a]}"; done
	while :; do
		read -r -p "  number: " a || return 1
		[[ $a =~ ^[0-9]+$ ]] && [ "$a" -ge 1 ] && [ "$a" -le "${#L[@]}" ] && break; echo "  type a number from the list"
	done
	printf -v "$1" '%s' "${L[a-1]}"; profile_save "$PROFILE"; say "saved in the profile: $1=${L[a-1]}"
}
ev_images() {  # show both images; c = change; missing ones must be picked
	local ok a
	while :; do
		echo; echo "  images (you program them by hand; bringup records which file was on the board):"
		ok=1
		if [ -n "$EV_IMG_TEST" ]; then ev_img_line TEST "$EV_IMG_TEST" || ok=0; else echo "    TEST  not set"; ok=0; fi
		if [ -n "$EV_IMG_BASE" ]; then ev_img_line BASE "$EV_IMG_BASE" || ok=0; else echo "    BASE  not set (baseline will be skipped)"; fi
		if [ "$ok" = 0 ]; then ev_pick_img EV_IMG_TEST "TEST image (the one under test)" || die "no TEST image"; continue; fi
		read -r -p "  Enter = use these   t = change TEST   b = change BASE: " a || a=""
		case $a in t|T) ev_pick_img EV_IMG_TEST "TEST image (the one under test)" ;; b|B) ev_pick_img EV_IMG_BASE "BASE image (known good)" ;; *) return 0 ;; esac
	done
}

ev_capture() {  # ev_capture <label: test|baseline> <image path on the FPGA PC>
	local L=$1 D="$EVD/$1" R="$RLOG/ev/$1" ocd addrs n
	rm -rf "$D"; mkdir -p "$D"; target_sh "mkdir -p '$R'"
	{ echo "programmed by hand before this capture:"; ev_img_info "$2" | awk -F'|' '{ if ($1 == "MISSING") print "file : " $2 " (NOT FOUND on the FPGA PC)"; else printf "file : %s\nsize : %s bytes\nmtime: %s\nmd5  : %s\n", $1, $2, $3, $4 }'; } > "$D/bitstream.txt"
	addrs=${EV_ADDRS:-0x1000}
	ocd="cd '$FPGA_OPENOCD_DIR' && ${ASKPASS_ENV}sudo $SUDO_A timeout"
	{
		echo "date      : $(date '+%F %T %z')"
		echo "capture   : $L"
		echo "FPGA PC   : $(target_sh 'hostname' 2>/dev/null)"
		echo "openocd   : $FPGA_OPENOCD_BIN"
		echo "version   : $(target_sh "cd '$FPGA_OPENOCD_DIR' && ./$(basename "$FPGA_OPENOCD_BIN") --version 2>&1 | head -n 1")"
		echo "adapter   : $(target_sh 'lsusb -d 1366: 2>/dev/null; lsusb -d 0403: 2>/dev/null' | head -n 1)"
		echo "config    : derived from $FPGA_OPENOCD_CFG (ev_base.cfg)"
		echo "SBA reads : $addrs  (EV_ADDRS)"
		echo "bringup   : $(git -C "$HERE" log -1 --format='%h %cs' 2>/dev/null || echo 'not a git checkout')"
	} > "$D/env.txt"
	target_in "cat > '$R/ev_base.cfg'" < "$EVD/ev_base.cfg"
	target_in "cat > '$R/evidence.tcl'" < "$EV_TCL_LOCAL"
	for n in 1 2; do
		say "$L: evidence run $n/2 ..."
		target_sh "$ocd 90 ./$(basename "$FPGA_OPENOCD_BIN") -f '$R/ev_base.cfg' -c init -c 'set EV_ADDRS {$addrs}' -f '$R/evidence.tcl' -c 'ev_all; shutdown'" > "$D/ev_run$n.log" 2>&1
		grep -q '^EV done' "$D/ev_run$n.log" || say "  run $n did not finish (see $D/ev_run$n.log)"
		sleep 1
	done
	say "$L: verbose OpenOCD examine (-d3) ..."
	target_sh "$ocd 40 ./$(basename "$FPGA_OPENOCD_BIN") -d3 -f '$R/ev_base.cfg' -c 'init; shutdown'" 2>&1 | gzip > "$D/ocd_d3.log.gz"
	grep -aE 'tap/device found|VTarget' "$D/ev_run1.log" | head -n 2 | sed 's/^/tap       : /' >> "$D/env.txt"
}

# ---- report ----
ev_row() {  # ev_row <key> <description> [decoder]
	local k=$1 d=$2 f=${3:-hex} a b
	a=${EVS[$k]:-}; b=${EVB[$k]:-}
	if [ "$HAVE_B" = 1 ]; then printf '| %s | `%s` %s | `%s` %s |\n' "$d" "$(hex "$a")" "$( [ "$f" = hex ] || $f "$a")" "$(hex "$b")" "$( [ "$f" = hex ] || $f "$b")"
	else printf '| %s | `%s` %s |\n' "$d" "$(hex "$a")" "$( [ "$f" = hex ] || $f "$a")"; fi
}
ev_verdicts() {  # ev_verdicts <assoc name> -> lines "key|text"
	local -n V=$1; local h e
	local hl; hl=$(hartsellen "${V[e2_dmcontrol_allones]:-}")
	echo "harts|harts in the debug module: $( [ "$hl" = 0 ] && echo '1 (hartsel width 0)' || { [ "$hl" = "?" ] && echo unknown || echo "up to $((1 << hl)) (hartsel width $hl)"; })"
	for h in 0 1; do
		e=${V[e3_h${h}_dmstatus_selected]:-}
		if [ "$h" = 1 ] && [ "$hl" = 0 ]; then echo "halt1|hart 1: not separate (hartsel width 0 - selecting 1 reaches hart 0)"; continue; fi
		if isnum "$e" && [ "$(bit $(( e )) 15)" = 1 ]; then echo "halt$h|hart $h: does not exist"; continue; fi
		e=${V[e3_h${h}_dmstatus_after_resume]:-}
		echo "resume$h|hart $h: resume request acknowledged (resumeack): $(isnum "$e" && { [ "$(bit $(( e )) 17)" = 1 ] && echo YES || echo NO; } || echo "n/a")"
		echo "halt$h|hart $h: plain halt request -> halted after 1 s: $(yn_halted "${V[e3_h${h}_dmstatus_halt_1s]:-}")"
		if isnum "${V[e4_h${h}_abstractcs]:-}"; then
			local acs=${V[e4_h${h}_abstractcs]} ce
			ce=$(( (acs >> 8) & 7 ))                          # cmderr = abstractcs[10:8]
			echo "abs$h|hart $h: abstract 'read dpc' cmderr = $(cmderr_txt "$ce")"
		fi
	done
	echo "resethalt|reset (ndmreset) with haltreq held -> halted: $(yn_halted "${V[e5_dmstatus]:-}")$(isnum "${V[e5_dmstatus]:-}" && [ "$(bit $(( V[e5_dmstatus] )) 19)" = 1 ] && echo ' (havereset seen: the reset itself works)')"
	echo "resethaltreq|setresethaltreq + reset -> halted: $(yn_halted "${V[e6_dmstatus]:-}")"
	isnum "${V[e7_dmcontrol_readback]:-}" && echo "hartreset|hartreset bit sticks (implemented): $( [ "$(bit $(( V[e7_dmcontrol_readback] )) 29)" = 1 ] && echo yes || echo no)"
	if [ -n "${V[e8_skipped]:-}" ]; then echo "sba|no system-bus access in this debug module (${V[e8_skipped]}) - memory (e.g. the boot address) cannot be read from the debugger"
	else
		for e in "${!V[@]}"; do
			[[ $e =~ ^e8_([0-9a-f]+)_sbdata0$ ]] || continue
			local a=${BASH_REMATCH[1]} s=${V[e8_${BASH_REMATCH[1]}_sbcs]:-}
			echo "sba_$a|bus read 0x$a: data $(hex "${V[$e]}"), $(isnum "$s" && echo "sberror $(( (s >> 12) & 7 )), sbbusyerror $(bit $(( s )) 22)" || echo "sbcs ${s:-n/a}")"
		done | sort
	fi
}
ev_repeat() {  # ev_repeat <dir>: same EV values in both runs?
	diff -q <(grep -a '^EV ' "$1/ev_run1.log" | grep -vE '^EV (start|done) ') <(grep -a '^EV ' "$1/ev_run2.log" | grep -vE '^EV (start|done) ') >/dev/null 2>&1 && echo yes || echo "NO - see ev_run1.log / ev_run2.log"
}

ev_report() {
	local s=$EVD/summary.md k t
	declare -A VS VB
	while IFS='|' read -r k t; do VS[$k]=$t; done < <(ev_verdicts EVS)
	[ "$HAVE_B" = 1 ] && while IFS='|' read -r k t; do VB[$k]=$t; done < <(ev_verdicts EVB)
	{
		echo "# Debug-module evidence: hart does not halt"
		echo
		echo "Captured $(date '+%F %T') by bringup (menu 4). Raw OpenOCD output is in \`test/\`$([ "$HAVE_B" = 1 ] && echo ' and `baseline/` (known-good image)'). Each capture ran the same script twice; the values below are from run 1."
		echo
		echo "## Verdicts"
		for k in harts resume0 halt0 abs0 resume1 halt1 abs1 resethalt resethaltreq hartreset sba $(printf '%s\n' "${!VS[@]}" "${!VB[@]}" | grep '^sba_' | sort -u); do
			[ -n "${VS[$k]:-}${VB[$k]:-}" ] || continue
			if [ "$HAVE_B" = 1 ]; then echo "- **test:** ${VS[$k]:-n/a}  /  **baseline:** ${VB[$k]:-n/a}"; else echo "- ${VS[$k]}"; fi
		done
		[ -n "${EV_WARN:-}" ] && printf '%s\n' "$EV_WARN" | sed '/^$/d; s/^/- **WARNING:** /'
		echo "- reproducible (run 1 = run 2): test $(ev_repeat "$EVD/test")$([ "$HAVE_B" = 1 ] && echo ", baseline $(ev_repeat "$EVD/baseline")")"
		echo
		echo "## Registers (run 1)"
		if [ "$HAVE_B" = 1 ]; then echo "| step | test image | baseline image |"; echo "|---|---|---|"
		else echo "| step | test image |"; echo "|---|---|"; fi
		ev_row e1_dmcontrol    "E1 dmcontrol as found"
		ev_row e1_dmstatus     "E1 dmstatus as found" dec_dmstatus
		ev_row e1_hartinfo     "E1 hartinfo" dec_hartinfo
		ev_row e1_abstractcs   "E1 abstractcs" dec_abstractcs
		ev_row e1_haltsum0     "E1 haltsum0"
		ev_row e1_sbcs         "E1 sbcs" dec_sbcs
		ev_row e2_dmcontrol_allones "E2 dmcontrol after hartsel = all ones"
		for h in 0 1; do
			ev_row e3_h${h}_dmstatus_selected     "E3 hart $h selected" dec_dmstatus
			ev_row e3_h${h}_dmstatus_after_resume "E3 hart $h after resumereq" dec_dmstatus
			ev_row e3_h${h}_dmstatus_halt_10ms    "E3 hart $h haltreq +10 ms" dec_dmstatus
			ev_row e3_h${h}_dmstatus_halt_1s      "E3 hart $h haltreq +1 s" dec_dmstatus
			ev_row e4_h${h}_abstractcs            "E4 hart $h abstract read dpc" dec_abstractcs
		done
		ev_row e5_dmstatus "E5 ndmreset with haltreq held, released" dec_dmstatus
		ev_row e6_dmstatus "E6 setresethaltreq + ndmreset" dec_dmstatus
		ev_row e7_dmcontrol_readback "E7 dmcontrol after writing hartreset"
		ev_row e8_sbcs "E8 sbcs" dec_sbcs
		for k in $(printf '%s\n' "${!EVS[@]}" | grep -E '^e8_[0-9a-f]+_sbdata0$' | sort); do
			ev_row "${k%_sbdata0}_sbcs" "E8 bus read ${k:3:-8}: sbcs" dec_sbcs
			ev_row "$k" "E8 bus read ${k:3:-8}: data"
		done
		echo
		echo "## Bitstreams"
		echo '```'; echo "test image:"; cat "$EVD/test/bitstream.txt"; [ "$HAVE_B" = 1 ] && { echo "baseline image:"; cat "$EVD/baseline/bitstream.txt"; }; echo '```'
		echo
		echo "## Reproduce (on the FPGA PC, nothing else using the J-Link)"
		echo '```'
		echo "sudo ./openocd -f ev_base.cfg -c init -c 'set EV_ADDRS {0x1000}' -f evidence.tcl -c 'ev_all; shutdown'"
		echo '```'
		echo "\`ev_base.cfg\` and \`evidence.tcl\` are in this folder. Every result line is \`EV <key> <value>\`."
		echo
		echo "## What each step does"
		echo "- **E1** reads the DM registers as found. **E2** writes hartsel = all ones and reads back how many bits stick (number of harts)."
		echo "- **E3** for hart 0 and 1: resumereq, then haltreq; dmstatus after 10 ms and 1 s. **E4** abstract command 'read dpc' (works only on a halted hart)."
		echo "- **E5** ndmreset with haltreq held, reset released, haltreq still held. **E6** setresethaltreq, then ndmreset. **E7** writes hartreset and reads back whether it is implemented."
		echo "- **E8** read-only system-bus reads (only with 32-bit SBA). At the end every hart gets resumereq and the DM is left idle. Nothing writes memory."
	} > "$s"
}

ev_finalize() {  # summary + zip from whatever has been captured so far
	EVS=(); EVB=(); HAVE_B=0
	[ -s "$EVD/test/ev_run1.log" ] || { say "nothing captured yet - no summary written"; return 1; }
	ev_parse "$EVD/test/ev_run1.log" EVS
	if [ -s "$EVD/baseline/ev_run1.log" ]; then ev_parse "$EVD/baseline/ev_run1.log" EVB; [ "${#EVB[@]}" -gt 2 ] && HAVE_B=1; fi
	ev_report
	rm -f "$EVZ"; ( cd "$SD" && zip -qr "$EVZ" evidence ) || say "zip failed - the folder $EVD has everything"
	status "$SD" "EVIDENCE: summary + zip written ($([ "$HAVE_B" = 1 ] && echo 'with baseline' || echo 'test image only'))"
}
ev_check_harts() {  # ev_check_harts <label> <expected harts: 1|2|any>: warn when the capture does not look like the expected image
	local -A X; ev_parse "$EVD/$1/ev_run1.log" X
	local hl; hl=$(hartsellen "${X[e2_dmcontrol_allones]:-}")
	[ "${#X[@]}" -gt 2 ] || { EV_WARN+="$1: no EV lines - OpenOCD did not reach the debug module (see $1/ev_run1.log)"$'\n'; say "WARNING: $1 capture has no results (see $EVD/$1/ev_run1.log)"; return 1; }
	if [ "$2" = 1 ] && [ "$hl" != 0 ]; then EV_WARN+="$1: the debug module shows more than one hart (hartsel width $hl) - was the single-core image really on the board?"$'\n'; say "WARNING: $1 shows hartsel width $hl - expected 1 hart"; return 1; fi
	if [ "$2" = 2 ] && [ "$hl" = 0 ]; then EV_WARN+="$1: the debug module shows one hart - was the dual-core image really programmed?"$'\n'; say "WARNING: $1 shows 1 hart - expected 2"; return 1; fi
	return 0
}
ev_step() {  # ev_step <n> <label> <image> <what> <expected harts> <skip key text>: prompt, capture, check (offers one re-capture)
	local n=$1 L=$2 img=$3 what=$4 exp=$5 a
	while :; do
		echo
		echo "  ---- Step $n of 2: $what ----"
		echo "  Program  ${img##*/}  now with your usual tool (full path on the FPGA PC: $img)."
		read -r -p "  Enter = it is programmed   k = it is already on the board   $6: " a || return 2
		case $a in q|Q|s|S) return 1 ;; esac
		BRINGUP_YES=1 clean_fpga_pc >/dev/null 2>&1 || true     # you already agreed to the cleanup at the start
		ev_capture "$L" "$img"
		ev_check_harts "$L" "$exp" && return 0
		read -r -p "  re-program and capture again? [y/N] " a || return 0
		[[ $a =~ ^[Yy] ]] || return 0
		EV_WARN=$(printf '%s' "$EV_WARN" | grep -v "^$L:")$'\n'
	done
}

run_evidence() {
	EVD="$SD/evidence"; mkdir -p "$EVD"; : > "$SD/.evidence"; HAVE_B=0; EV_WARN=""
	EVZ="$SD/evidence_$(date +%Y%m%d-%H%M).zip"
	status "$SD" "EVIDENCE: start"
	# old evidence folders of this tool on the FPGA PC (only folders with an ev/ subfolder, never the current one)
	target_sh "for d in $REMOTE_LOGS/*/; do [ -d \"\$d/ev\" ] && [ \"\${d%/}\" != '$RLOG' ] && rm -rf \"\$d\"; done; true" 2>/dev/null
	target_sh "cat '$FPGA_OPENOCD_CFG'" 2>/dev/null | ev_base_cfg > "$EVD/ev_base.cfg" \
		|| die "no 'jtag newtap' line in $FPGA_OPENOCD_CFG - cannot build the evidence config"
	cp -f "$EV_TCL_LOCAL" "$EVD/evidence.tcl"
	trap 'echo; say "stopped - writing what was captured so far"; ev_finalize; ev_done; exit 0' INT
	ev_images
	local exp_t=any exp_b=any                                # a C-only profile compares a 1-hart image with a 2-hart baseline
	[ "${CORES:-both}" = c ] && { exp_t=1; exp_b=2; }
	ev_step 1 test "$EV_IMG_TEST" "TEST image (under test)" "$exp_t" "q = quit" || { ev_done; return 0; }
	ev_finalize && say "test-image results written - from here on there is always something to send"
	if [ -n "$EV_IMG_BASE" ]; then
		if ev_step 2 baseline "$EV_IMG_BASE" "BASE image (known good)" "$exp_b" "s = skip the baseline"; then
			BASELINE_DONE=1; ev_finalize
		fi
	fi
	trap - INT
	ev_done
}
ev_done() {
	echo
	[ -s "$EVD/summary.md" ] || say "nothing captured - no summary or zip (run menu 4 again when the board is ready)"
	[ -s "$EVD/summary.md" ] && sed -n '/^## Verdicts/,/^## Registers/p' "$EVD/summary.md" | sed '$d' | sed 's/^/  /'
	echo
	[ -f "$EVZ" ] && say "evidence zip : $EVZ"
	[ -s "$EVD/summary.md" ] && say "summary      : $EVD/summary.md   (send it with the zip to the RTL designer)"
	[ "${BASELINE_DONE:-0}" = 1 ] && say "NOTE: the board now has the BASE image ${EV_IMG_BASE##*/} - re-program ${EV_IMG_TEST##*/} before the next test"
	return 0
}
