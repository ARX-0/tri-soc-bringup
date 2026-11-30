#!/usr/bin/env bash
# profiles.sh - memory configuration (.mc) profiles: the settings you would otherwise type every time.
# A profile is a plain KEY=value file in profiles/<name>.mc (git-ignored). Source this file after lib.sh.
# It never holds the FPGA PC's IP or any password: those are asked, or read from the profile's credentials file (below).

PROFILE_DIR="$HERE/profiles"
PROFILE_KEYS="LOG_ROOT SANITY_DIR TESTS UART0 UART1 BAUD UART_MODE UART0_TX UART1_TX PORTS_OK DEFAULT_TESTS LINUX_ELF LINUX_IMAGE LINUX_IMAGE_ADDR CCLASS_ELF"

profile_defaults() {
	LOG_ROOT=""; SANITY_DIR=""; UART0=""; UART1=""; BAUD=115200
	TESTS=""               # sanity tests file in the bringup folder (empty = sanity.tests); SANITY_TESTS=<path> overrides it
	UART_MODE=dual         # dual = each core has its own UART (cores run together); single = one shared UART (cores run one after another)
	UART0_TX=0x100004      # UART0 transmit register (I-Class side), used by the port check
	UART1_TX=0x100104      # UART1 transmit register (C-Class side)
	PORTS_OK=0             # 1 = the port check confirmed which ttyUSB is UART0 / UART1
	DEFAULT_TESTS=""       # test ids ticked at start (empty = all)
	# GDB run modes (./bringup.sh --linux / --cclass / --both); paths on the FPGA PC, ~ = home there
	LINUX_ELF="~/atul/fw_payload_i_class.elf"   # I-Class (:3333): load
	LINUX_IMAGE="~/atul/Image"                   # I-Class (:3333): restore <image> binary <addr>
	LINUX_IMAGE_ADDR=0x804000000
	CCLASS_ELF="~/atul/trisoc-shakti.elf"        # C-Class (:3334): load
}

profile_load() {  # profile_load <file>
	profile_defaults
	# shellcheck disable=SC1090
	[ -f "$1" ] && . "$1"
	return 0
}

profile_save() {  # profile_save <file>
	local k
	{
		echo "# bringup memory configuration profile - edit freely; never holds the IP or a password"
		for k in $PROFILE_KEYS; do printf '%s=%q\n' "$k" "${!k}"; done
	} > "$1"
}

profile_seed() {  # first profile: take what earlier versions already remembered
	profile_defaults
	local SAN_UART0="" SAN_UART1="" SAN_BAUD=""
	# shellcheck disable=SC1091
	[ -f "$HERE/sanity.uart" ] && . "$HERE/sanity.uart"
	UART0=$SAN_UART0; UART1=$SAN_UART1; BAUD=${SAN_BAUD:-115200}
	SANITY_DIR=$(sed -n 's/^SANITY_DIR=//p' "$HERE/sanity.conf" 2>/dev/null | head -n 1)
	SANITY_DIR=$(eval echo "$SANITY_DIR")
	LOG_ROOT=${LAST_LOG_ROOT:-}
	profile_save "$1"
}

PROFILE_FIELDS=(
"LOG_ROOT|log folder (this PC)"
"SANITY_DIR|test pack folder (on the FPGA PC)"
"TESTS|sanity tests file (in the bringup folder; empty = sanity.tests)"
"UART0|UART0 port - I-Class (hart 0)"
"UART1|UART1 port - C-Class (hart 1)"
"BAUD|baud"
"UART_MODE|UART mode (dual = 2 UARTs, cores together; single = 1 UART, one core at a time)"
"UART0_TX|UART0 TX register (port check)"
"UART1_TX|UART1 TX register (port check)"
"PORTS_OK|ports checked (1 = yes, 0 = check again)"
"DEFAULT_TESTS|tests ticked at start (ids, space separated; empty = all)"
"LINUX_ELF|--linux/--both: I-Class ELF to load (on the FPGA PC)"
"LINUX_IMAGE|--linux/--both: I-Class image to restore (binary)"
"LINUX_IMAGE_ADDR|--linux/--both: restore address"
"CCLASS_ELF|--cclass/--both: C-Class ELF to load (on the FPGA PC)"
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
			LINUX_IMAGE_ADDR)  [[ $v =~ ^0x[0-9a-fA-F]+$ ]] || { echo "  use a hex address like 0x804000000"; continue; } ;;
			PORTS_OK)          [[ $v == 0 || $v == 1 ]] || { echo "  0 or 1"; continue; } ;;
			LOG_ROOT)          v=${v/#\~/$HOME} ;;
		esac
		printf -v "$k" '%s' "$v"
		[[ $k == UART0 || $k == UART1 ]] && PORTS_OK=0          # new port: check it again at the next run
		profile_save "$f"; echo "  saved"
	done
}

# ---- login per profile: <bringup folder>/.config/credentials/<profile>.env (mode 600, git-ignored) ----
# Format (one KEY=value per line, value taken literally - no quotes, no $ expansion):
#   FPGA_HOST=user@ip      blank = the FPGA is on this PC
#   FPGA_PW=<ssh login password>
#   SUDO_PW=<sudo password>   only when it differs from FPGA_PW; blank = try FPGA_PW
CRED_DIR=${BRINGUP_CRED_DIR:-$HERE/.config/credentials}
cred_file() { echo "$CRED_DIR/$(basename "$1" .mc).env"; }   # cred_file <profile .mc path>

cred_load() {  # cred_load <file>: sets CRED_HOST CRED_PW CRED_SUDO_PW; 1 when there is no file
	local f=$1 line k v
	CRED_HOST=""; CRED_PW=""; CRED_SUDO_PW=""
	[ -f "$f" ] || return 1
	if [ "$(stat -c %a "$f")" != 600 ] && [ "$(stat -c %a "$f")" != 400 ]; then
		chmod 600 "$f" && say "credentials file was readable by others - set to mode 600: $f"
	fi
	while IFS= read -r line || [ -n "$line" ]; do
		line=${line%$'\r'}
		[[ $line =~ ^[[:space:]]*(#|$) ]] && continue
		k=${line%%=*}; k=${k//[[:space:]]/}; v=${line#*=}
		case $k in
			FPGA_HOST) CRED_HOST=$v ;;
			FPGA_PW)   CRED_PW=$v ;;
			SUDO_PW)   CRED_SUDO_PW=$v ;;
		esac
	done < "$f"
	return 0
}

cred_save() {  # cred_save <file> <host> <login pw> <sudo pw>: written with mode 600 in a mode-700 folder, never printed
	local f=$1
	mkdir -p "$(dirname "$f")" && chmod 700 "$(dirname "$f")" || return 1
	( umask 077
	  { echo "# tri-soc-bringup login for profile $(basename "$f" .env) - keep private, never commit"
	    printf 'FPGA_HOST=%s\nFPGA_PW=%s\nSUDO_PW=%s\n' "$2" "$3" "$4"; } > "$f.tmp" ) && mv -f "$f.tmp" "$f"
}

# ---- gtkterm / UART settings for the debug session: <bringup folder>/.config/uart.env (git-ignored, edit freely) ----
UART_ENV=${BRINGUP_UART_ENV:-$HERE/.config/uart.env}
uart_env_load() {  # sets U0_PORT U0_BAUD U1_PORT U1_BAUD GT_CRLF from uart.env (created with defaults when missing); blank = keep the profile's
	local line k v
	U0_PORT=""; U0_BAUD=""; U1_PORT=""; U1_BAUD=""; GT_CRLF=1
	if [ ! -f "$UART_ENV" ]; then
		mkdir -p "$(dirname "$UART_ENV")"
		cat > "$UART_ENV" <<'EOF'
# gtkterm / UART settings for the FPGA debug session (ports on the FPGA PC). Edit freely; read on every run.
# These win over the profile's UART0 / UART1 / BAUD. Leave a value empty to use the profile's.
# I-Class (hart 0)
UART0_PORT=/dev/ttyUSB0
UART0_BAUD=230400
# C-Class (hart 1)
UART1_PORT=/dev/ttyUSB1
UART1_BAUD=230400
# gtkterm "CR LF auto" (Configuration menu): 1 = on, 0 = off
GTKTERM_CRLF_AUTO=1
EOF
		say "created $UART_ENV (UART0 /dev/ttyUSB0, UART1 /dev/ttyUSB1, 230400) - edit it to change port or baud"
	fi
	while IFS= read -r line || [ -n "$line" ]; do
		line=${line%$'\r'}
		[[ $line =~ ^[[:space:]]*(#|$) ]] && continue
		k=${line%%=*}; k=${k//[[:space:]]/}; v=${line#*=}; v=${v%%#*}; v=${v//[[:space:]]/}
		case $k in
			UART0_PORT) U0_PORT=$v ;;
			UART0_BAUD) [[ -z $v || $v =~ ^[0-9]+$ ]] && U0_BAUD=$v || say "uart.env: UART0_BAUD '$v' is not a number - ignored" ;;
			UART1_PORT) U1_PORT=$v ;;
			UART1_BAUD) [[ -z $v || $v =~ ^[0-9]+$ ]] && U1_BAUD=$v || say "uart.env: UART1_BAUD '$v' is not a number - ignored" ;;
			GTKTERM_CRLF_AUTO) case $v in 0|1) GT_CRLF=$v ;; "") ;; *) say "uart.env: GTKTERM_CRLF_AUTO '$v' must be 0 or 1 - using 1" ;; esac ;;
		esac
	done < "$UART_ENV"
}

pick_profile() {  # sets PROFILE (path of the chosen .mc file)
	local files=() f i ans name n
	mkdir -p "$PROFILE_DIR"
	if [ -n "${BRINGUP_PROFILE:-}" ] && [ -f "$PROFILE_DIR/$BRINGUP_PROFILE.mc" ]; then   # auto-start: no question
		PROFILE="$PROFILE_DIR/$BRINGUP_PROFILE.mc"; profile_load "$PROFILE"
		say "profile: $BRINGUP_PROFILE (auto-start; ./bringup.sh --menu to choose)"; return 0
	fi
	while :; do
		mapfile -t files < <(ls -1 "$PROFILE_DIR"/*.mc 2>/dev/null)
		if [ "${#files[@]}" -eq 0 ]; then
			profile_seed "$PROFILE_DIR/default.mc"
			files=("$PROFILE_DIR/default.mc")
			say "created profiles/default.mc from your earlier settings"
		fi
		echo; echo "  Configuration profiles (bringup/profiles/*.mc):"
		for i in "${!files[@]}"; do
			f=${files[i]}; profile_load "$f"
			printf '    %d) %-14s tests %s  UART0 %s / UART1 %s @%s  %s UART  ports %s  log: %s\n' $((i + 1)) "$(basename "$f" .mc)" \
				"${TESTS:-sanity.tests}" "${UART0:-?}" "${UART1:-?}" "$BAUD" "${UART_MODE:-dual}" "$([ "$PORTS_OK" = 1 ] && echo checked || echo 'not checked')" "${LOG_ROOT:-?}"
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
