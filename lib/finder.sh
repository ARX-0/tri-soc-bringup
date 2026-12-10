#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck disable=SC2034  # library: its globals are used by the scripts that source it
#
# lib/finder.sh - finds tool paths, lets you pick one, and checks them (PASS / FAIL table).
# Sourced by lib/common.sh; needs say/die from there and, for FPGA paths, target_sh/target_in
# from lib/fpga_common.sh.
#
# Nothing is typed in blindly: each value is searched for, the candidates are listed with their
# version, and you pick a number, type another path (o) or skip an optional value (s).

# ---------------------------------------------------------------------------
# PATH_TABLE - every machine-specific value. One row per value:
#
#   name | what it is | how to find it | check | mode | optional
#
#   how to find it:
#     exe:NAME          executable NAME (PATH, then the search roots)
#     dir:MARKER[+HINT] folder that contains MARKER (a file or sub-path)
#     file:NAME[+HINT]  file called NAME
#     cfg:VAR           any *.cfg next to the file already chosen for VAR
#     ask:              not searched - you type it or skip it
#     +HINT             also search under that variable's folder (+^VAR = under its parent folder)
#   check:  exe | file | dir | mountcmd   (values must be absolute paths)
#   mode:   fpga (searched on the FPGA PC) | sim (searched on this PC)
#   optional: 1 = may be skipped (stored as NONE)
#
# Search roots: BRINGUP_ROOTS (space separated "folder:depth", searched first) plus the defaults below.
# Example for a lab with shared tools:  BRINGUP_ROOTS="/tools/hw_tools:4 /media:6" ./bringup.sh
# ---------------------------------------------------------------------------
# shellcheck disable=SC2016  # stays literal on purpose
DEFAULT_ROOTS='/opt:4 /usr/local:4 $HOME:6'   # $HOME is expanded where the search runs (maybe the FPGA PC)

PATH_TABLE=(
"FPGA_OPENOCD_BIN|OpenOCD - the JTAG debug server that GDB connects to|exe:openocd|exe|fpga|0"
"FPGA_OPENOCD_CFG|OpenOCD config for the FPGA JTAG chain (a .cfg next to the binary)|cfg:FPGA_OPENOCD_BIN|file|fpga|0"
"FPGA_GDB_BIN|RISC-V GDB - the debugger that attaches to OpenOCD|exe:riscv64-unknown-elf-gdb|exe|fpga|0"
"FPGA_ENV_SCRIPT|Script sourced in every pane before the tools start (e.g. Vivado settings64.sh)|ask:|file|fpga|1"
"FPGA_MOUNT_CMD|Command that mounts shared lab tools before the start (e.g. sudo mount server:/tools /tools)|ask:|mountcmd|fpga|1"
"TRISOC_ROOT|Tri-SoC source tree (its bin/ holds the simulator 'out')|dir:Soc.bsv|dir|sim|0"
"SDK_ROOT|Tri-SoC SDK (has software/examples)|dir:software/examples+^TRISOC_ROOT|dir|sim|0"
"SIM_OCD_CFG|OpenOCD config for the simulator (remote-bitbang into ./out)|file:shakti_ocd.cfg+SDK_ROOT|file|sim|0"
"SIM_GCC|RISC-V GCC - compiles the programs (make software)|exe:riscv64-unknown-elf-gcc|exe|sim|0"
"SIM_ELF2HEX|elf2hex - turns the program ELF into code.mem|exe:elf2hex|exe|sim|0"
"SIM_OPENOCD|OpenOCD for the simulator|exe:openocd|exe|sim|0"
"SIM_GDB|RISC-V GDB for the simulator|exe:riscv64-unknown-elf-gdb|exe|sim|0"
)

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------
_res() {  # _res <PASS|FAIL|SKIP> <name> <detail>: one line of the path table
	case $1 in
		PASS) printf '  \033[32m[PASS]\033[0m %-18s %s\n' "$2" "$3" ;;
		FAIL) printf '  \033[31m[FAIL]\033[0m %-18s %s\n' "$2" "$3" ;;
		SKIP) printf '  \033[33m[SKIP]\033[0m %-18s %s\n' "$2" "$3" ;;
	esac
}

where_of() { [[ $1 == fpga || $1 == sanity ]] && echo target || echo local; }   # where_of <mode>

run_where() {  # run_where <local|target> <bash script>: the script goes in on stdin, so quoting never breaks
	if [ "$1" = target ]; then target_in "bash -s" <<<"$2"; else bash -s <<<"$2"; fi
}

check_ok() {  # check_ok <kind> <value> <local|target>: silent and strict (blank and relative paths fail)
	local kind=$1 val=$2 w=$3 q cmd
	[ -n "$val" ] || return 1
	printf -v q '%q' "$val"
	case $kind in
		dir)      cmd="case $q in /*) [ -d $q ] ;; *) false ;; esac" ;;
		file)     cmd="case $q in /*) [ -f $q ] ;; *) false ;; esac" ;;
		exe)      cmd="case $q in /*) [ -f $q ] && [ -x $q ] ;; *) false ;; esac" ;;
		mountcmd) cmd="printf '%s' $q | grep -qE '(^|[[:space:];&])mount([[:space:]]|\$)'" ;;
		*)        return 0 ;;
	esac
	if [ "$w" = target ]; then target_sh "$cmd"; else bash -c "$cmd"; fi
}

check_one() {  # check_one <name> <kind> <value> <where> <optional>: prints one PASS/FAIL/SKIP line
	local name=$1 kind=$2 val=$3 w=$4 opt=$5
	if [ "$opt" = 1 ] && { [ -z "$val" ] || [ "$val" = NONE ]; }; then _res SKIP "$name" "(skipped)"; return 0; fi
	if check_ok "$kind" "$val" "$w"; then _res PASS "$name" "$val"
	else _res FAIL "$name" "${val:-empty}  (not found${w:+ on $w})"; return 1; fi
}

# ---------------------------------------------------------------------------
# Search script: runs where the tool lives (this PC or the FPGA PC, over ssh).
# Placeholders __X__ are replaced (shell-quoted) before it runs. Prints one line per
# candidate: path <US> short description <US> where it was found.
# ---------------------------------------------------------------------------
read -r -d '' SEARCH_TEMPLATE <<'EOS'
TYPE=__TYPE__; MAIN=__MAIN__; HINT=__HINT__; CFGREF=__CFGREF__
ROOTS=__ROOTS__
U=$(printf '\037')
emit() { printf '%s%s%s\n' "$1" "$U" "$2"; }
skip_dirs() { timeout 5 find "$@" -not -path '*/.git/*' -not -path '*/.cache/*' 2>/dev/null | head -n 20; }   # find, max 5 s / 20 hits
list() {
	case $TYPE in
		exe) IFS=:; for d in $PATH; do [ -n "$d" ] && [ -f "$d/$MAIN" ] && [ -x "$d/$MAIN" ] && emit "$d/$MAIN" "on PATH"; done; unset IFS ;;
		cfg) for f in "$(dirname "$CFGREF")"/*.cfg; do [ -f "$f" ] && emit "$f" "next to $(basename "$CFGREF")"; done
		     return ;;
	esac
	for r in $HINT $ROOTS; do
		p=${r%:*}; dp=${r##*:}
		[ -d "$p" ] || continue
		case $TYPE in
			exe)  skip_dirs "$p" -maxdepth "$dp" -type f -name "$MAIN" -perm -u+x | while read -r f; do emit "$f" "found under $p"; done ;;
			file) skip_dirs "$p" -maxdepth "$dp" -type f -name "$MAIN" | while read -r f; do emit "$f" "found under $p"; done ;;
			dir)  case $MAIN in
			        */*) skip_dirs "$p" -maxdepth "$dp" -path "*/$MAIN" ;;
			        *)   skip_dirs "$p" -maxdepth "$dp" -name "$MAIN" ;;
			      esac | while read -r f; do emit "${f%/$MAIN}" "found under $p"; done ;;
		esac
	done
}
list | { seen=""
	while IFS=$U read -r c s; do
		[ -n "$c" ] || continue
		k=$(readlink -f "$c" 2>/dev/null || echo "$c")
		case "|$seen|" in *"|$k|"*) continue ;; esac
		seen="$seen|$k"
		case $TYPE in
			exe) d=$(timeout 3 "$c" --version </dev/null 2>&1 | head -n 1 | cut -c1-60) ;;
			dir) if [ "$MAIN" = Soc.bsv ]; then if [ -x "$c/bin/out" ]; then d="simulator built"; else d="no bin/out yet"; fi
			     else d="$(ls "$c" 2>/dev/null | wc -l) items"; fi ;;
			*)   d=$(date -r "$c" +%F 2>/dev/null) ;;
		esac
		printf '%s%s%s%s%s\n' "$c" "$U" "$d" "$U" "$s"
	done; }
EOS

# search_candidates <type> <main> <hint root> <cfg ref> <local|target>: fills CP (paths), CD (descriptions), CS (sources)
search_candidates() {
	local type=$1 main=$2 hint=$3 cfgref=$4 w=$5 kind=$6 script out line v src roots
	roots="${BRINGUP_ROOTS:+$BRINGUP_ROOTS }$DEFAULT_ROOTS"
	script=$SEARCH_TEMPLATE
	script=${script//__TYPE__/$(printf '%q' "$type")}
	script=${script//__MAIN__/$(printf '%q' "$main")}
	script=${script//__HINT__/$(printf '%q' "$hint")}
	script=${script//__CFGREF__/$(printf '%q' "$cfgref")}
	script=${script//__ROOTS__/\"$roots\"}          # left unquoted on purpose: $HOME expands where it runs
	out=$(run_where "$w" "$script") || true
	while IFS=$'\037' read -r line v src; do
		[ -n "$line" ] || continue
		check_ok "$kind" "$line" "$w" || continue
		CP+=("$line"); CD+=("$v"); CS+=("$src")
	done <<<"$out"
}

# sort_candidates <preferred folder name>: folders named like the project first, then ones with a built simulator
sort_candidates() {
	local pref=$1 order idx i k1 k2 np=() nd=() ns=()
	order=$(for ((i = 0; i < ${#CP[@]}; i++)); do
		k1=1; [ "$(basename "${CP[i]}")" = "$pref" ] && k1=0
		k2=1; [ "${CD[i]}" = "simulator built" ] && k2=0
		echo "$k1 $k2 $i"
	done | sort -k1,1n -k2,2n -k3,3n | awk '{print $3}')
	for idx in $order; do np+=("${CP[idx]}"); nd+=("${CD[idx]}"); ns+=("${CS[idx]}"); done
	CP=("${np[@]}"); CD=("${nd[@]}"); CS=("${ns[@]}")
}

# pick_path <table row> <n> <total>: search, list, let the user choose; sets the variable named in the row
pick_path() {
	local entry=$1 pos=$2 total=$3 name desc spec kind mode opt w where_txt
	local type main hint="" hroot="" cfgref="" n i ans val v
	IFS='|' read -r name desc spec kind mode opt <<<"$entry"
	w=$(where_of "$mode"); where_txt="this PC"; [ "$w" = target ] && where_txt="the FPGA PC"
	type=${spec%%:*}; main=${spec#*:}
	[[ $main == *+* ]] && { hint=${main#*+}; main=${main%%+*}; }
	CP=(); CD=(); CS=()
	echo; say "[$pos/$total] $name - $desc"

	if [ "$type" != ask ]; then
		if [ -n "$hint" ]; then
			case $hint in ^*) v=${hint#^}; hroot=$(dirname "${!v:-/nonexistent}") ;; *) hroot=${!hint:-} ;; esac
			[ -n "$hroot" ] && [ -d "$hroot" ] && hint="$hroot:8" || hint=""
		fi
		[ "$type" = cfg ] && cfgref=${!main}
		search_candidates "$type" "$main" "$hint" "$cfgref" "$w" "$kind"
		case $name in
			TRISOC_ROOT) [ "${#CP[@]}" -gt 1 ] && sort_candidates trisoc ;;
			SDK_ROOT)    [ "${#CP[@]}" -gt 1 ] && sort_candidates trisoc_sdk ;;
		esac
	fi

	n=${#CP[@]}
	if [ "$n" -gt 0 ]; then
		echo "      found $n:"
		for ((i = 0; i < n; i++)); do
			printf '    %d) %s\n' $((i + 1)) "${CP[i]}"
			printf '         %s  [%s]\n' "${CD[i]:-}" "${CS[i]}"
		done
	elif [ "$type" != ask ]; then
		echo "      nothing found automatically"
	fi
	echo "    o) enter $([ "$kind" = mountcmd ] && echo 'the command' || echo 'another path')"
	[ "$opt" = 1 ] && echo "    s) skip (not needed)"
	local def=o; [ "$n" -gt 0 ] && def=1; [ "$type" = ask ] && [ "$opt" = 1 ] && def=s
	while :; do
		read -e -r -p "  choose [$def]: " ans || die "input closed while choosing $name"
		ans=${ans:-$def}
		case $ans in
			[0-9]*) if [[ $ans =~ ^[0-9]+$ ]] && [ "$((10#$ans))" -ge 1 ] && [ "$((10#$ans))" -le "$n" ]; then val=${CP[10#$ans-1]}
			        else echo "  no option $ans"; continue; fi ;;
			/*|\~*) val=$ans ;;
			o|O)    read -e -r -p "  $([ "$kind" = mountcmd ] && echo command || echo path) (blank = back): " val || die "input closed while choosing $name"
			        [ -n "$val" ] || continue ;;
			s|S)    if [ "$opt" = 1 ]; then val=NONE; else echo "  this one is required"; continue; fi ;;
			*)      echo "  type a number, o (other path) or s (skip), or paste a full path"; continue ;;
		esac
		val=${val/#\~/$HOME}
		[ "$val" = NONE ] || check_ok "$kind" "$val" "$w" \
			|| { echo "  '$val' is not a valid $kind on $where_txt (absolute path needed) - try again"; continue; }
		break
	done
	printf -v "$name" '%s' "$val"
}

# resolve_paths <fpga|sim>: keep saved values that still pass; search + pick the rest; save
resolve_paths() {
	local mode=$1 w entry name desc spec kind emode opt total=0 pos=0 changed=0 val
	w=$(where_of "$mode")
	for entry in "${PATH_TABLE[@]}"; do IFS='|' read -r name desc spec kind emode opt <<<"$entry"; [ "$emode" = "$mode" ] && total=$((total + 1)); done
	for entry in "${PATH_TABLE[@]}"; do
		IFS='|' read -r name desc spec kind emode opt <<<"$entry"
		[ "$emode" = "$mode" ] || continue
		pos=$((pos + 1)); val=${!name}
		if [ "${RECONF:-0}" != 1 ]; then
			[ "$val" = NONE ] && [ "$opt" = 1 ] && continue
			check_ok "$kind" "$val" "$w" && continue
		fi
		[ $changed = 0 ] && { echo; say "Looking for the $mode tools. I only ask when a value is missing or no longer works."; }
		pick_path "$entry" "$pos" "$total"; changed=1; derive
	done
	[ $changed = 1 ] && { save_conf; say "saved $CONF"; }
	derive
}

# ---------------------------------------------------------------------------
# System tools each mode needs (not in PATH_TABLE: they come from the OS)
# ---------------------------------------------------------------------------
check_tools_sim() {
	local t p bad=0
	for t in tmux make; do
		if p=$(command -v "$t"); then _res PASS "$t" "$p"; else _res FAIL "$t" "not installed"; bad=1; fi
	done
	if [ -x "$SIM_OUT" ]; then _res PASS simulator "$SIM_OUT"; else _res FAIL simulator "$SIM_OUT missing - build the sim first"; bad=1; fi
	return $bad
}

check_tools_fpga() {  # NEED_GUI=0 (sanity / evidence mode): gtkterm and an X display are not needed
	local bad=0 p
	if p=$(command -v tmux); then _res PASS tmux "$p"; else _res FAIL tmux "install: sudo apt install tmux"; bad=1; fi
	if target_sh 'command -v socat >/dev/null'; then RELAY_OK=1; _res PASS socat "UART logs are recorded automatically in debug mode"
	else RELAY_OK=0; _res SKIP socat "not on the FPGA PC - debug-mode UART logs must be saved by hand (sudo apt install socat)"; fi
	[ "${NEED_GUI:-1}" = 1 ] || return $bad
	if target_sh 'command -v gtkterm >/dev/null'; then _res PASS gtkterm "on the FPGA PC"
	else _res FAIL gtkterm "on the FPGA PC: sudo apt install gtkterm"; bad=1; fi
	# shellcheck disable=SC2016  # $DISPLAY must expand on the FPGA PC
	if [ -n "$(target_x 'echo $DISPLAY')" ]; then _res PASS display "X window forwarding works"
	else _res FAIL display "no X display (ssh -X needs xauth on the FPGA PC, and a desktop session here)"; bad=1; fi
	return $bad
}

# check_group <fpga|sim> [fix 0|1]: final PASS/FAIL table; with fix=1 failed values are searched once more
check_group() {
	local mode=$1 fix=${2:-0} round entry name desc spec kind emode opt w fails extra pos
	w=$(where_of "$mode")
	for round in 1 2; do
		fails=(); extra=0
		echo; say "Path check ($mode)"
		for entry in "${PATH_TABLE[@]}"; do
			IFS='|' read -r name desc spec kind emode opt <<<"$entry"
			[ "$emode" = "$mode" ] || continue
			check_one "$name" "$kind" "${!name}" "$w" "$opt" || fails+=("$entry")
		done
		if [ "$mode" = sim ]; then check_tools_sim || extra=1; else check_tools_fpga || extra=1; fi
		if [ ${#fails[@]} -eq 0 ] && [ $extra = 0 ]; then say "PASS - all paths resolved"; return 0; fi
		if [ "$fix" != 1 ] || [ "$round" != 1 ] || [ ${#fails[@]} -eq 0 ]; then break; fi
		echo; say "Searching again for the failed values"
		pos=0
		for entry in "${fails[@]}"; do pos=$((pos + 1)); pick_path "$entry" "$pos" "${#fails[@]}"; derive; done
		save_conf
	done
	say "FAIL - fix the entries above (./bringup.sh --reconfigure) and run again"
	return 1
}
