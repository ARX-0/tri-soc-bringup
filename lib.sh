#!/usr/bin/env bash
# lib.sh - helpers shared by bringup.sh, fpga.sh and sim.sh (source it, do not run it).

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="$HERE/bringup.conf"
KEEP_SESSIONS=30         # dated session folders kept per mode (fpga/sim), oldest deleted at the next run; 0 = keep all. Edit freely.

# ---------------------------------------------------------------------------
# 1. PATH TABLE - everything machine specific. Nothing is typed in blindly: each value is
#    found automatically, listed, and you pick one (or type another path).
#    name | what it is | how to find it | check | where (fpga|sim) | optional (1 = may be skipped)
#    find:  exe:NAME[@SHORTHAND]  executable called NAME (PATH, what the shorthand adds to PATH, known folders)
#           dir:MARKER[+HINT]     folder containing MARKER (a file or sub-path)
#           file:NAME[+HINT]      file called NAME
#           cfg:VAR               *.cfg next to the file chosen for VAR
#           alias:SHORTHAND       what a shell shorthand really does (script it sources / command it runs)
#    +HINT = also search under that variable's folder (+^VAR = under its parent folder)
#    check: exe file dir mountcmd (values must be absolute paths)
# ---------------------------------------------------------------------------
PATH_TABLE=(
"FPGA_OPENOCD_BIN|OpenOCD - the JTAG debug server that GDB connects to|exe:openocd|exe|fpga|0"
"FPGA_OPENOCD_CFG|OpenOCD config for the FPGA JTAG chain (a .cfg next to the binary)|cfg:FPGA_OPENOCD_BIN|file|fpga|0"
"FPGA_GDB_BIN|RISC-V GDB - the debugger that attaches to OpenOCD|exe:riscv64-unknown-elf-gdb@riscvmul|exe|fpga|0"
"FPGA_ENV_SCRIPT|Tool environment script (what the shorthand v24 sources, e.g. Vivado settings)|alias:v24|file|fpga|1"
"FPGA_MOUNT_CMD|Command that mounts the shared lab tools (what the shorthand hwmountnfs runs)|alias:hwmountnfs|mountcmd|fpga|1"
"TRISOC_ROOT|Tri-SoC source tree (its bin/ holds the simulator 'out')|dir:Soc.bsv|dir|sim|0"
"SDK_ROOT|Tri-SoC SDK (has software/examples)|dir:software/examples+^TRISOC_ROOT|dir|sim|0"
"SIM_SCRIPTS_DIR|Helper scripts: generate_codemem.sh, save_sim.sh, clear_bin_files.sh|dir:generate_codemem.sh+HERE|dir|sim|0"
"SIM_OCD_CFG|OpenOCD config for the simulator (remote-bitbang into ./out)|file:shakti_ocd.cfg+SDK_ROOT|file|sim|0"
"SIM_GCC|RISC-V GCC - compiles the programs (make software)|exe:riscv64-unknown-elf-gcc|exe|sim|0"
"SIM_ELF2HEX|elf2hex - turns the program ELF into code.mem|exe:elf2hex|exe|sim|0"
"SIM_OPENOCD|OpenOCD for the simulator|exe:openocd|exe|sim|0"
"SIM_GDB|RISC-V GDB for the simulator|exe:riscv64-unknown-elf-gdb|exe|sim|0"
)

# ---------------------------------------------------------------------------
# 2. DERIVED PATHS - computed from the values above, never asked
# ---------------------------------------------------------------------------
derive() {
	local t d
	BIN_DIR=$TRISOC_ROOT/bin
	SIM_OUT=$BIN_DIR/out
	SDK_EXAMPLES=$SDK_ROOT/software/examples
	VCD=$BIN_DIR/logs/vlt_dump.vcd
	SIM_LOGS=$LOG_ROOT/sim_session
	SIM_RESULTS=$LOG_ROOT/sim_results
	FPGA_LOGS=$LOG_ROOT/fpga_session
	FPGA_OPENOCD_DIR=""; FPGA_OPENOCD_CMD=""
	if [ -n "$FPGA_OPENOCD_BIN" ]; then
		FPGA_OPENOCD_DIR=$(dirname "$FPGA_OPENOCD_BIN")
		FPGA_OPENOCD_CMD="sudo ./$(basename "$FPGA_OPENOCD_BIN") -f $FPGA_OPENOCD_CFG"
	fi
	SIM_TOOLS_PATH=""
	for t in "$SIM_GCC" "$SIM_ELF2HEX" "$SIM_OPENOCD" "$SIM_GDB"; do
		[ -n "$t" ] || continue
		d=$(dirname "$t")
		case ":$SIM_TOOLS_PATH:" in *":$d:"*) ;; *) SIM_TOOLS_PATH=${SIM_TOOLS_PATH:+$SIM_TOOLS_PATH:}$d ;; esac
	done
}
has_val() { [ -n "${!1}" ] && [ "${!1}" != NONE ]; }   # a skipped optional value is stored as NONE

# ---------------------------------------------------------------------------
# 3. Small helpers
# ---------------------------------------------------------------------------
say()  { printf '\033[1;36m[bringup]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[bringup] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
port_up() { ss -ltn 2>/dev/null | grep -q ":$1 "; }
free_gb() { df --output=avail -BG "$HOME" | tail -1 | tr -dc 0-9; }

# ---------------------------------------------------------------------------
# 4. Config: load, save, log folder
# ---------------------------------------------------------------------------
load_conf() {
	local entry name
	for entry in "${PATH_TABLE[@]}"; do IFS='|' read -r name _ <<<"$entry"; printf -v "$name" '%s' ""; done
	LOG_ROOT=""; LAST_LOG_ROOT=""
	# shellcheck disable=SC1090
	[ -f "$CONF" ] && . "$CONF"
	LAST_LOG_ROOT=${LAST_LOG_ROOT:-$LOG_ROOT}   # an old saved LOG_ROOT only serves as the default answer
	LOG_ROOT=""                                 # the real value is asked on every run (ask_log_root)
	derive
}

save_conf() {
	derive
	local entry name
	{
		echo "# bringup.conf - written by bringup.sh. Values are absolute paths found by the script and picked by you."
		echo "# Edit one by hand, or run ./bringup.sh --reconfigure to search and pick again. NONE = skipped on purpose."
		echo "# ---- PICKED ----"
		for entry in "${PATH_TABLE[@]}"; do
			IFS='|' read -r name _ <<<"$entry"
			printf '%s=%q\n' "$name" "${!name}"
		done
		printf '# last log folder, offered as the default at the next run (the folder is asked every run)\nLAST_LOG_ROOT=%q\n' "$LAST_LOG_ROOT"
		echo
		echo "# ---- DERIVED (recomputed on every run, do not edit) ----"
		for name in BIN_DIR SIM_OUT SDK_EXAMPLES VCD FPGA_OPENOCD_DIR FPGA_OPENOCD_CMD SIM_TOOLS_PATH; do
			printf '%s=%q\n' "$name" "${!name}"
		done
	} > "$CONF"
}

ask_log_root() {  # asked on every run: where the dated session folder goes
	local v def=${LAST_LOG_ROOT:-$HOME/Documents/bringup_logs}
	while :; do
		read -e -r -p "  Log folder (a dated subfolder is created inside) [$def]: " v
		v=${v:-$def}; v=${v/#\~/$HOME}
		mkdir -p "$v" 2>/dev/null && [ -w "$v" ] && break
		echo "  cannot write to $v - try another folder"
	done
	LOG_ROOT=$(cd "$v" && pwd); LAST_LOG_ROOT=$LOG_ROOT
	save_conf; derive
}

# ---------------------------------------------------------------------------
# 5. Path check (PASS / FAIL) - shared by the finder below and the final table
# ---------------------------------------------------------------------------
_res() {  # $1 PASS|FAIL|SKIP  $2 name  $3 detail
	case $1 in
		PASS) printf '  \033[32m[PASS]\033[0m %-18s %s\n' "$2" "$3" ;;
		FAIL) printf '  \033[31m[FAIL]\033[0m %-18s %s\n' "$2" "$3" ;;
		SKIP) printf '  \033[33m[SKIP]\033[0m %-18s %s\n' "$2" "$3" ;;
	esac
}

run_where() {  # run_where <local|target> <bash script>: script goes in on stdin, so quoting never breaks
	if [ "$1" = target ]; then target_in "bash -s" <<<"$2"; else bash -s <<<"$2"; fi
}

check_ok() {  # check_ok <kind> <value> <local|target>: silent, strict (blank and relative paths fail)
	local kind=$1 val=$2 w=$3 q cmd
	[ -n "$val" ] || return 1
	printf -v q '%q' "$val"
	case $kind in
		dir)       cmd="case $q in /*) [ -d $q ] ;; *) false ;; esac" ;;
		file)      cmd="case $q in /*) [ -f $q ] ;; *) false ;; esac" ;;
		exe)       cmd="case $q in /*) [ -f $q ] && [ -x $q ] ;; *) false ;; esac" ;;
		mountcmd)  cmd="printf '%s' $q | grep -qE '(^|[[:space:];&])mount([[:space:]]|\$)'" ;;
		*)         return 0 ;;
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
# 6. Dynamic finder: search -> list what was found -> you pick one or type another path
# ---------------------------------------------------------------------------
read -r -d '' SEARCH_TEMPLATE <<'EOS'
TYPE=__TYPE__; MAIN=__MAIN__; HINT=__HINT__; EXTRA=__EXTRA__; ALI=__ALI__; CFGREF=__CFGREF__
ROOTS=__ROOTS__
U=$(printf '\037')
emit() { printf '%s%s%s\n' "$1" "$U" "$2"; }
list() {
	case $TYPE in
		exe)
			for d in $EXTRA; do [ -f "$d/$MAIN" ] && [ -x "$d/$MAIN" ] && emit "$d/$MAIN" "via shorthand $ALI"; done
			IFS=:; for d in $PATH; do [ -n "$d" ] && [ -f "$d/$MAIN" ] && [ -x "$d/$MAIN" ] && emit "$d/$MAIN" "on PATH"; done; unset IFS ;;
		cfg)
			for f in "$(dirname "$CFGREF")"/*.cfg; do [ -f "$f" ] && emit "$f" "next to $(basename "$CFGREF")"; done
			return ;;
	esac
	for r in $HINT $ROOTS; do
		p=${r%:*}; dp=${r##*:}
		[ -d "$p" ] || continue
		case $TYPE in
			exe)  timeout 5 find "$p" -maxdepth "$dp" -type f -name "$MAIN" -perm -u+x -not -path '*/.git/*' -not -path '*/.cache/*' 2>/dev/null | head -n 20 \
			        | while read -r f; do emit "$f" "found under $p"; done ;;
			file) timeout 5 find "$p" -maxdepth "$dp" -type f -name "$MAIN" -not -path '*/.git/*' -not -path '*/.cache/*' 2>/dev/null | head -n 20 \
			        | while read -r f; do emit "$f" "found under $p"; done ;;
			dir)  case $MAIN in
			        */*) timeout 5 find "$p" -maxdepth "$dp" -path "*/$MAIN" -not -path '*/.git/*' -not -path '*/.cache/*' 2>/dev/null | head -n 20 ;;
			        *)   timeout 5 find "$p" -maxdepth "$dp" -name "$MAIN" -not -path '*/.git/*' -not -path '*/.cache/*' 2>/dev/null | head -n 20 ;;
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
			dir) if [ "$MAIN" = Soc.bsv ]; then if [ -x "$c/bin/out" ]; then d="simulator built"; else d="no bin/out yet"; fi; else d="$(ls "$c" 2>/dev/null | wc -l) items"; fi ;;
			*)   d=$(date -r "$c" +%F 2>/dev/null) ;;
		esac
		printf '%s%s%s%s%s\n' "$c" "$U" "$d" "$U" "$s"
	done; }
EOS

read -r -d '' ALIAS_TEMPLATE <<'EOS'
N=__NAME__
a=$(bash -ic "alias $N" 2>/dev/null </dev/null | head -n 1)
t=$(bash -ic "type $N" 2>/dev/null </dev/null | head -n 12 | tr '\n' ' ' | tr -s ' ')
[ -n "$a$t" ] || exit 0
echo "DEF ${a:-$t}"
case "$a$t" in
	*mount*)
		m=$(printf '%s' "$a" | sed -n "s/^alias [^=]*='\(.*\)'\$/\1/p")
		[ -n "$m" ] && echo "MOUNT $(bash -ic "cat <<EOT
$m
EOT" 2>/dev/null </dev/null | head -n 1)" ;;
	*)
		r=$(timeout 20 bash -ic "b=\$PATH; $N >/dev/null 2>&1; echo \"@@\$b@@\$PATH\"" 2>/dev/null </dev/null | grep '@@' | tail -n 1)
		b=$(echo "$r" | cut -d@ -f3); p=$(echo "$r" | cut -d@ -f5)
		IFS=:; for d in $p; do case ":$b:" in *":$d:"*) ;; *) [ -n "$d" ] && echo "DIR $d" ;; esac; done; unset IFS
		w=$(printf '%s' "$a$t" | grep -oE '(source|\.) +[A-Za-z0-9_$/.{}~-]+' | head -n 1 | awk '{print $2}')
		if [ -n "$w" ]; then f=$(bash -ic "eval echo $w" 2>/dev/null </dev/null | tail -n 1); [ -f "$f" ] && echo "FILE $f"; fi ;;
esac
EOS

alias_info() {  # alias_info <name> <local|target>: what does the shorthand do? sets ALIAS_DEF ALIAS_DIRS ALIAS_FILE ALIAS_MOUNT
	local out line tag rest
	ALIAS_DEF=""; ALIAS_DIRS=""; ALIAS_FILE=""; ALIAS_MOUNT=""
	out=$(run_where "$2" "${ALIAS_TEMPLATE//__NAME__/$1}") || true
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		tag=${line%% *}; rest=${line#* }
		case $tag in DEF) ALIAS_DEF=$rest ;; DIR) ALIAS_DIRS+="$rest " ;; FILE) ALIAS_FILE=$rest ;; MOUNT) ALIAS_MOUNT=$rest ;; esac
	done <<<"$out"
}

pick_path() {  # pick_path <table entry> <n> <total>: find, list, let the user choose; sets the variable
	local entry=$1 pos=$2 total=$3 name desc spec kind mode opt w=local where_txt="this PC"
	local type main hint="" ali="" extra="" cfgref="" hroot="" roots script out line n i ans val v
	local pref="" order idx k1 k2 np=() nd=() ns=()
	ALIAS_DEF=""; ALIAS_DIRS=""; ALIAS_FILE=""; ALIAS_MOUNT=""
	IFS='|' read -r name desc spec kind mode opt <<<"$entry"
	[[ $mode == fpga || $mode == sanity ]] && { w=target; where_txt="the FPGA PC"; }
	type=${spec%%:*}; main=${spec#*:}
	[[ $main == *+* ]] && { hint=${main#*+}; main=${main%%+*}; }
	[[ $type == exe && $main == *@* ]] && { ali=${main#*@}; main=${main%@*}; }
	[ "$type" = alias ] && ali=$main
	CP=(); CD=(); CS=()
	echo; say "[$pos/$total] $name - $desc"

	if [ -n "$ali" ]; then
		alias_info "$ali" "$w"
		if [ -n "$ALIAS_DEF" ]; then
			echo "      shorthand '$ali' on $where_txt: ${ALIAS_DEF:0:160}"
			[ -n "$ALIAS_DIRS" ] && echo "      ...it adds to PATH: $ALIAS_DIRS"
			[ -n "$ALIAS_FILE" ] && echo "      ...it sources: $ALIAS_FILE"
			[ -n "$ALIAS_MOUNT" ] && echo "      ...it runs: $ALIAS_MOUNT"
		else
			echo "      (no shorthand '$ali' on $where_txt - searching instead)"
		fi
	fi

	case $type in
		alias)
			if [ "$kind" = file ] && [ -n "$ALIAS_FILE" ] && check_ok file "$ALIAS_FILE" "$w"; then CP+=("$ALIAS_FILE"); CD+=("environment script"); CS+=("sourced by '$ali'"); fi
			if [ "$kind" = mountcmd ] && [ -n "$ALIAS_MOUNT" ]; then CP+=("$ALIAS_MOUNT"); CD+=("mount command"); CS+=("run by '$ali'"); fi ;;
		*)
			if [ -n "$hint" ]; then
				case $hint in ^*) v=${hint#^}; hroot=$(dirname "${!v:-/nonexistent}") ;; *) hroot=${!hint:-} ;; esac
				[ -n "$hroot" ] && [ -d "$hroot" ] && hint="$hroot:8" || hint=""
			fi
			[ "$type" = cfg ] && cfgref=${!main}
			roots=${BRINGUP_ROOTS:-}
			script=$SEARCH_TEMPLATE
			script=${script//__TYPE__/$(printf '%q' "$type")}
			script=${script//__MAIN__/$(printf '%q' "$main")}
			script=${script//__HINT__/$(printf '%q' "$hint")}
			script=${script//__EXTRA__/$(printf '%q' "$ALIAS_DIRS")}
			script=${script//__ALI__/$(printf '%q' "$ali")}
			script=${script//__CFGREF__/$(printf '%q' "$cfgref")}
			if [ -n "$roots" ]; then script=${script//__ROOTS__/$(printf '%q' "$roots")}
			else script=${script//__ROOTS__/\"/tools/hw_tools:4 /opt:4 /usr/local:4 \$HOME:6 /media:6\"}; fi
			out=$(run_where "$w" "$script") || true
			while IFS=$'\037' read -r line v ans; do
				[ -n "$line" ] || continue
				check_ok "$kind" "$line" "$w" || continue
				CP+=("$line"); CD+=("$v"); CS+=("$ans")
			done <<<"$out" ;;
	esac

	case $name in TRISOC_ROOT) pref=trisoc ;; SDK_ROOT) pref=trisoc_sdk ;; esac
	if [ -n "$pref" ] && [ "${#CP[@]}" -gt 1 ]; then   # likely candidates first: folder named like the project, then ones with a built simulator
		order=$(for ((i = 0; i < ${#CP[@]}; i++)); do
			k1=1; [ "$(basename "${CP[i]}")" = "$pref" ] && k1=0
			k2=1; [ "${CD[i]}" = "simulator built" ] && k2=0
			echo "$k1 $k2 $i"
		done | sort -k1,1n -k2,2n -k3,3n | awk '{print $3}')
		for idx in $order; do np+=("${CP[idx]}"); nd+=("${CD[idx]}"); ns+=("${CS[idx]}"); done
		CP=("${np[@]}"); CD=("${nd[@]}"); CS=("${ns[@]}")
	fi

	n=${#CP[@]}
	if [ "$n" -gt 0 ]; then
		echo "      found $n:"
		for ((i = 0; i < n; i++)); do
			printf '    %d) %s\n' $((i + 1)) "${CP[i]}"
			printf '         %s  [%s]\n' "${CD[i]:-}" "${CS[i]}"
		done
	else
		echo "      nothing found automatically"
	fi
	echo "    o) enter another path"
	[ "$opt" = 1 ] && echo "    s) skip (not needed)"
	while :; do
		read -e -r -p "  choose [$([ "$n" -gt 0 ] && echo 1 || echo o)]: " ans || die "input closed while choosing $name"
		[ -z "$ans" ] && ans=$([ "$n" -gt 0 ] && echo 1 || echo o)
		case $ans in
			[0-9]*) if [[ $ans =~ ^[0-9]+$ ]] && [ "$((10#$ans))" -ge 1 ] && [ "$((10#$ans))" -le "$n" ]; then val=${CP[10#$ans-1]}; else echo "  no option $ans"; continue; fi ;;
			/*|\~*) val=$ans ;;
			o|O)    read -e -r -p "  $([ "$kind" = mountcmd ] && echo command || echo path) (blank = back): " val || die "input closed while choosing $name"
			        [ -n "$val" ] || continue ;;
			s|S)    if [ "$opt" = 1 ]; then val=NONE; else echo "  this one is required"; continue; fi ;;
			*)      echo "  type a number, o (other path) or s (skip), or paste a full path"; continue ;;
		esac
		val=${val/#\~/$HOME}
		[ "$val" = NONE ] || check_ok "$kind" "$val" "$w" || { echo "  '$val' is not a valid $kind on $where_txt (absolute path needed) - try again"; continue; }
		break
	done
	printf -v "$name" '%s' "$val"
}

resolve_paths() {  # resolve_paths fpga|sim: keep saved values that still pass; find + list + pick the rest
	local mode=$1 w=local entry name desc spec kind emode opt total=0 pos=0 changed=0 val
	[[ $mode == fpga || $mode == sanity ]] && w=target
	for entry in "${PATH_TABLE[@]}"; do IFS='|' read -r name desc spec kind emode opt <<<"$entry"; [ "$emode" = "$mode" ] && total=$((total + 1)); done
	for entry in "${PATH_TABLE[@]}"; do
		IFS='|' read -r name desc spec kind emode opt <<<"$entry"
		[ "$emode" = "$mode" ] || continue
		pos=$((pos + 1)); val=${!name}
		if [ "${RECONF:-0}" != 1 ]; then
			[ "$val" = NONE ] && [ "$opt" = 1 ] && continue
			check_ok "$kind" "$val" "$w" && continue
		fi
		[ $changed = 0 ] && { echo; say "Looking for the $mode tools and paths. I only ask when a value is missing or no longer works."; }
		pick_path "$entry" "$pos" "$total"; changed=1; derive
	done
	[ $changed = 1 ] && { save_conf; say "saved $CONF"; }
	derive
}

# Extra tools every mode needs (not in the table because they come from the system)
check_tools_sim() {
	local t p bad=0
	for t in tmux make; do
		p=$(command -v "$t") && _res PASS "$t" "$p" || { _res FAIL "$t" "not installed"; bad=1; }
	done
	for t in generate_codemem.sh save_sim.sh clear_bin_files.sh; do
		[ -f "$SIM_SCRIPTS_DIR/$t" ] && _res PASS "$t" "$SIM_SCRIPTS_DIR" || { _res FAIL "$t" "missing in $SIM_SCRIPTS_DIR"; bad=1; }
	done
	[ -x "$SIM_OUT" ] && _res PASS "simulator" "$SIM_OUT" || { _res FAIL "simulator" "$SIM_OUT missing - build the sim first"; bad=1; }
	return $bad
}
check_tools_fpga() {
	local bad=0 p
	p=$(command -v tmux) && _res PASS tmux "$p" || { _res FAIL tmux "install: sudo apt install tmux"; bad=1; }
	target_sh 'command -v gtkterm >/dev/null' && _res PASS gtkterm "on FPGA PC" || { _res FAIL gtkterm "on FPGA PC: sudo apt install gtkterm"; bad=1; }
	if target_sh 'command -v socat >/dev/null'; then RELAY_OK=1; _res PASS socat "UART logs are recorded automatically in debug mode"
	else RELAY_OK=0; _res SKIP socat "not installed on the FPGA PC - debug-mode UART logs must be saved by hand (sudo apt install socat)"; fi
	if [ -n "$(target_x 'echo $DISPLAY')" ]; then _res PASS display "X window forwarding works"
	else _res FAIL display "no X display (ssh -X needs xauth on the FPGA PC, and a desktop session here)"; bad=1; fi
	return $bad
}

# check_group fpga|sim fix(0|1): final PASS/FAIL table; on FAIL (fix=1) search + pick the failed values once more.
check_group() {
	local mode=$1 fix=${2:-0} round entry name desc spec kind emode opt w fails extra pos
	for round in 1 2; do
		fails=(); extra=0
		echo; say "Path check ($mode)"
		for entry in "${PATH_TABLE[@]}"; do
			IFS='|' read -r name desc spec kind emode opt <<<"$entry"
			[ "$emode" = "$mode" ] || continue
			w=local; [[ $emode == fpga || $emode == sanity ]] && w=target
			check_one "$name" "$kind" "${!name}" "$w" "$opt" || fails+=("$entry")
		done
		if [ "$mode" = sim ]; then check_tools_sim || extra=1; else check_tools_fpga || extra=1; fi
		if [ ${#fails[@]} -eq 0 ] && [ $extra = 0 ]; then say "PASS - all paths resolved"; return 0; fi
		[ "$fix" = 1 ] && [ "$round" = 1 ] && [ ${#fails[@]} -gt 0 ] || break
		echo; say "Searching again for the failed values"
		pos=0
		for entry in "${fails[@]}"; do pos=$((pos + 1)); pick_path "$entry" "$pos" "${#fails[@]}"; derive; done
		save_conf
	done
	say "FAIL - fix the entries above (./bringup.sh --reconfigure) and run again"
	return 1
}

# ---------------------------------------------------------------------------
# 6. Dated session logging (used identically by FPGA and SIM)
# ---------------------------------------------------------------------------
new_session() {  # new_session <root> <fpga|sim> -> prints the new dated folder; remembers it in /tmp/bringup-<mode>-$USER.state for 'stop'
	mkdir -p "$1"
	if [ "$KEEP_SESSIONS" -gt 0 ]; then
		find "$1" -mindepth 1 -maxdepth 1 -type d -name '20[0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]' -printf '%T@ %p\n' \
			| sort -rn | tail -n +"$KEEP_SESSIONS" | cut -d' ' -f2- | while read -r old; do rm -rf -- "$old"; done
	fi
	# loose files left by the very first script version (only this exact naming) in the log folder above
	find "$(dirname "$1")" -maxdepth 1 -type f -regextype posix-extended \
		-regex '.*/(gdb_cpu[01]|openocd|uart[12])_[0-9]{8}_[0-9]{6}\.log' -delete 2>/dev/null
	local d; d=$1/$(date +%Y%m%d-%H%M%S)
	mkdir -p "$d" && ln -sfn "$d" "$1/latest"
	echo "$d" > "/tmp/bringup-$2-$USER.state"
	echo "$d"
}
status() { echo "$(date '+%F %T') $2" >> "$1/status.log"; }   # status <session-folder> <text>

label() {  # label <pane-id> <title> <bg colour> <log name> <session-folder>: title, tint, and ANSI-stripped log file
	tmux set-option -p -t "$1" @name "$2"
	tmux select-pane -t "$1" -P "bg=$3"
	tmux pipe-pane -o -t "$1" "sed -u -e 's/\\x1b\\[[0-9;?]*[a-zA-Z]//g' -e 's/\\r//g' >> '$5/$4.log'"
}

pane_wrap() {  # pane_wrap <session-folder> <command...>: pane waits for <folder>/.ready so the log misses nothing
	local d=$1; shift
	printf 'bash -c %q' "until [ -e $(printf '%q' "$d/.ready") ]; do sleep 0.2; done; $*"
}

tmux_look() {  # tmux_look <window-target>: titles on pane borders, keep dead panes readable
	tmux set-option -w -t "$1" pane-border-status top
	tmux set-option -w -t "$1" pane-border-format " #[bold]#{@name} "
	tmux set-option -w -t "$1" remain-on-exit on
}
