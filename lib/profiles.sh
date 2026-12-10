#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck disable=SC2034  # library: its globals are used by the scripts that source it
#
# lib/profiles.sh - .mc profiles: the per-board settings you would otherwise type every run.
# A profile is a plain KEY=value file in local/profiles/<name>.mc (git-ignored); edit it by hand or from
# the profile menu. It never holds the FPGA PC's IP or a password: those are asked every run.
# Source this file after lib/common.sh.
#
# Provides: profile_defaults, profile_load, profile_save, profile_edit, pick_profile (sets PROFILE)

PROFILE_KEYS="LOG_ROOT SANITY_DIR TESTS CORES CORE_ID UART0 UART1 BAUD UART_MODE UART0_TX UART1_TX PORTS_OK DEFAULT_TESTS EV_IMG_TEST EV_IMG_BASE"
CORES_PROFILE=""        # when set, profile_save writes this CORES value instead of the session's (see same_hart_check)

profile_defaults() {
	LOG_ROOT=""; SANITY_DIR=""; UART0=""; UART1=""; BAUD=115200
	TESTS=""               # sanity tests file, relative to local/ or absolute (empty = local/sanity.tests); SANITY_TESTS=<path> overrides it
	UART_MODE=dual         # dual = each core has its own UART (cores run together); single = one shared UART (cores run one after another)
	UART0_TX=0x100004      # UART0 transmit register (I-Class side), used by the port check
	UART1_TX=0x100104      # UART1 transmit register (C-Class side)
	PORTS_OK=0             # 1 = the port check confirmed which ttyUSB is UART0 / UART1
	DEFAULT_TESTS=""       # test ids ticked at start (empty = all)
	CORES=both             # both = I-Class (GDB :3333) + C-Class (:3334); c = C-Class only (single-core bitstream, GDB :3334)
	EV_IMG_TEST=""         # menu 4 (debug evidence): image under test on the FPGA PC (.pdi/.bit), programmed by you
	EV_IMG_BASE=""         # menu 4: known-good image for the side-by-side baseline (optional)
	CORE_ID=auto           # CORES=c: hart index the C-Class answers on (auto = probe 0, then 1, and save the one that works)
}

profile_load() {  # profile_load <file>
	profile_defaults
	# shellcheck disable=SC1090
	[ -f "$1" ] && . "$1"
	return 0
}

profile_save() {  # profile_save <file>
	local k CORES=${CORES_PROFILE:-$CORES}     # local shadow: ${!k} below sees the value to save
	{
		echo "# bringup profile - edit freely; never holds the IP or a password (see examples/profile.mc.example)"
		for k in $PROFILE_KEYS; do printf '%s=%q\n' "$k" "${!k}"; done
	} > "$1"
}

PROFILE_FIELDS=(
"LOG_ROOT|log folder (this PC)"
"SANITY_DIR|test pack folder (on the FPGA PC)"
"TESTS|sanity tests file (in local/, or an absolute path; empty = sanity.tests)"
"CORES|cores in the bitstream (both = I-Class + C-Class; c = C-Class only)"
"CORE_ID|C-Class hart index for CORES=c (auto, 0 or 1)"
"EV_IMG_TEST|evidence: image under test on the FPGA PC (.pdi/.bit)"
"EV_IMG_BASE|evidence: known-good baseline image on the FPGA PC (.pdi/.bit)"
"UART0|UART0 port - I-Class (hart 0)"
"UART1|UART1 port - C-Class (hart 1)"
"BAUD|baud"
"UART_MODE|UART mode (dual = 2 UARTs, cores together; single = 1 UART, one core at a time)"
"UART0_TX|UART0 TX register (port check)"
"UART1_TX|UART1 TX register (port check)"
"PORTS_OK|ports checked (1 = yes, 0 = check again)"
"DEFAULT_TESTS|tests ticked at start (ids, space separated; empty = all)"
)

profile_edit() {  # profile_edit <file>: pick a field by number, type the new value, Enter = done
	local f=$1 i k label ans v
	profile_load "$f"
	while :; do
		echo; echo "  edit $(basename "$f"):"
		for i in "${!PROFILE_FIELDS[@]}"; do
			IFS='|' read -r k label <<<"${PROFILE_FIELDS[i]}"
			printf '    %d) %-58s %s\n' $((i + 1)) "$label" "${!k}"
		done
		read -r -p "  field number (Enter = done): " ans || return 0
		[ -z "$ans" ] && return 0
		if ! [[ $ans =~ ^[0-9]+$ ]] || [ "$((10#$ans))" -lt 1 ] || [ "$((10#$ans))" -gt "${#PROFILE_FIELDS[@]}" ]; then echo "  type a field number"; continue; fi
		IFS='|' read -r k label <<<"${PROFILE_FIELDS[10#$ans-1]}"
		read -e -r -p "  new $label (Enter keeps '${!k}'): " v || return 0
		[ -z "$v" ] && continue
		case $k in
			BAUD)              [[ $v =~ ^[0-9]+$ ]] || { echo "  baud must be a number"; continue; } ;;
			UART0_TX|UART1_TX) [[ $v =~ ^(0x[0-9a-fA-F]+|none)$ ]] || { echo "  use a hex address like 0x100004, or none (skip this core in the port check)"; continue; } ;;
			PORTS_OK)          [[ $v == 0 || $v == 1 ]] || { echo "  0 or 1"; continue; } ;;
			CORES)             [[ $v == both || $v == c ]] || { echo "  both or c"; continue; } ;;
			CORE_ID)           [[ $v == auto || $v == 0 || $v == 1 ]] || { echo "  auto, 0 or 1"; continue; } ;;
			EV_IMG_TEST|EV_IMG_BASE) [[ $v =~ \.(pdi|bit)$ ]] || { echo "  a .pdi or .bit file path on the FPGA PC"; continue; } ;;
			LOG_ROOT)          v=${v/#\~/$HOME} ;;
		esac
		printf -v "$k" '%s' "$v"
		[[ $k == UART0 || $k == UART1 ]] && PORTS_OK=0          # new port: check it again at the next run
		profile_save "$f"; echo "  saved"
	done
}

pick_profile() {  # sets PROFILE (path of the chosen .mc file)
	local files=() f i ans name n
	mkdir -p "$PROFILE_DIR"
	while :; do
		mapfile -t files < <(ls -1 "$PROFILE_DIR"/*.mc 2>/dev/null)
		if [ "${#files[@]}" -eq 0 ]; then
			profile_defaults; profile_save "$PROFILE_DIR/default.mc"
			files=("$PROFILE_DIR/default.mc")
			say "created local/profiles/default.mc - e1 edits it"
		fi
		echo; echo "  Profiles (local/profiles/*.mc):"
		for i in "${!files[@]}"; do
			f=${files[i]}; profile_load "$f"
			if [ "${CORES:-both}" = c ]; then
				printf '    %d) %-14s tests %s  C-CLASS ONLY (hart %s)  UART %s @%s  log: %s\n' $((i + 1)) "$(basename "$f" .mc)" \
					"${TESTS:-sanity.tests}" "${CORE_ID:-auto}" "${UART1:-?}" "$BAUD" "${LOG_ROOT:-?}"
			else
				printf '    %d) %-14s tests %s  UART0 %s / UART1 %s @%s  %s UART  ports %s  log: %s\n' $((i + 1)) "$(basename "$f" .mc)" \
					"${TESTS:-sanity.tests}" "${UART0:-?}" "${UART1:-?}" "$BAUD" "${UART_MODE:-dual}" "$([ "$PORTS_OK" = 1 ] && echo checked || echo 'not checked')" "${LOG_ROOT:-?}"
			fi
		done
		echo "    n) new profile    e<number>) edit a profile    d<number>) delete a profile"
		read -r -p "  choose [1]: " ans || die "input closed"
		ans=${ans:-1}
		n=${ans#[eEdD]}
		if [[ $ans =~ ^[0-9]+$ ]] && [ "$((10#$ans))" -ge 1 ] && [ "$((10#$ans))" -le "${#files[@]}" ]; then PROFILE=${files[10#$ans-1]}; break
		elif [[ $ans =~ ^[eEdD][0-9]+$ ]] && [ "$((10#$n))" -ge 1 ] && [ "$((10#$n))" -le "${#files[@]}" ]; then
			f=${files[10#$n-1]}
			if [[ $ans == [eE]* ]]; then profile_edit "$f"
			else
				read -r -p "  delete $(basename "$f")? [y/N] " name || die "input closed"
				[[ $name =~ ^[Yy] ]] && rm -f -- "$f" && echo "  deleted $(basename "$f")"
			fi
		elif [[ $ans == n || $ans == N ]]; then
			read -r -p "  name for the new profile (letters, digits, _ -): " name || die "input closed"
			[[ $name =~ ^[A-Za-z0-9_-]+$ ]] || { echo "  only letters, digits, _ and -"; continue; }
			PROFILE="$PROFILE_DIR/$name.mc"
			[ -e "$PROFILE" ] && { echo "  $name already exists - pick it from the list"; continue; }
			profile_defaults; profile_save "$PROFILE"; break
		else
			echo "  type a number, n, e<number> or d<number>"
		fi
	done
	profile_load "$PROFILE"
	say "profile: $(basename "$PROFILE" .mc)"
}
