#!/usr/bin/env bash
# lib.sh - helpers shared by bringup.sh, fpga.sh and sim.sh (source it, do not run it).

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="$HERE/bringup.conf"
KEEP_SESSIONS=0          # 0 = keep every dated log folder; N>0 = keep the newest N (only YYYYmmdd-HHMMSS folders are pruned)

# ---------------------------------------------------------------------------
# 1. PATH TABLE - every machine-specific value, asked once and saved in bringup.conf
#    name | question | default ($VARS are expanded) | check kind | used by (fpga|sim|both)
#    check kinds: dir  dirmk(create)  dirs(colon list)  file  file@VAR(relative to dir in VAR)
#                 cmd  text(no check)   prefix ? = blank allowed
#    (the log folder is NOT here: it is asked on every run, see ask_log_root)
# ---------------------------------------------------------------------------
PATH_TABLE=(
"FPGA_OPENOCD_DIR|OpenOCD folder on the FPGA PC|/media/gnr/scratch1/NSM/athiram/openocd_files_NSM|dir|fpga"
"FPGA_OPENOCD_BIN|OpenOCD binary (name inside that folder)|openocd|file@FPGA_OPENOCD_DIR|fpga"
"FPGA_OPENOCD_CFG|OpenOCD config (name inside that folder)|openocd_bscan2e.cfg|file@FPGA_OPENOCD_DIR|fpga"
"FPGA_GDB_BIN|RISC-V GDB command on the FPGA PC|riscv64-unknown-elf-gdb|cmd|fpga"
"FPGA_MOUNT_CMD|Command that mounts the shared tools (- = none)|hwmountnfs|?cmd|fpga"
"FPGA_ENV_CMD|Command that sets up the tool environment (- = none)|v24|?cmd|fpga"
"GDB_ENV_CMD|Command that puts RISC-V GDB on PATH (- = none)|riscvmul|?cmd|fpga"
"TRISOC_ROOT|Tri-SoC root (has bin/ with the simulator 'out')|\$HOME/Documents/NSM/trisoc|dir|sim"
"SDK_ROOT|Tri-SoC SDK root (has software/examples)|\$HOME/Documents/NSM/trisoc_sdk|dir|sim"
"SIM_SCRIPTS_DIR|Folder with generate_codemem.sh clear_bin_files.sh save_sim.sh|\$HERE/sim_scripts|dir|sim"
"SIM_OCD_CFG|OpenOCD config for the simulator (remote-bitbang)|\$SDK_ROOT/bsp/third_party/shakti_ocd.cfg|file|sim"
"SIM_TOOLS_PATH|Extra PATH dirs, colon separated (gcc, verilator, bsc, openocd, elf2hex)|/tools/hw_tools/gcc/riscv64/bin:/tools/hw_tools/v26/verilator_5.034/bin:/tools/hw_tools/bsc/bsc-2025.01.1-ubuntu-22.04/bin:/opt/openocd/bin:/opt/riscv/bin:/opt/spike/bin|dirs|sim"
)

# ---------------------------------------------------------------------------
# 2. DERIVED PATHS - computed from the table above, never asked
# ---------------------------------------------------------------------------
derive() {
	BIN_DIR=$TRISOC_ROOT/bin
	SIM_OUT=$BIN_DIR/out
	SDK_EXAMPLES=$SDK_ROOT/software/examples
	VCD=$BIN_DIR/logs/vlt_dump.vcd
	SIM_LOGS=$LOG_ROOT/sim_session
	SIM_RESULTS=$LOG_ROOT/sim_results
	FPGA_LOGS=$LOG_ROOT/fpga_session
	FPGA_OPENOCD_CMD="sudo ./$FPGA_OPENOCD_BIN -f $FPGA_OPENOCD_CFG"
}

# ---------------------------------------------------------------------------
# 3. Small helpers
# ---------------------------------------------------------------------------
say()  { printf '\033[1;36m[bringup]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[bringup] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
port_up() { ss -ltn 2>/dev/null | grep -q ":$1 "; }
free_gb() { df --output=avail -BG "$HOME" | tail -1 | tr -dc 0-9; }

# ---------------------------------------------------------------------------
# 4. Config: load, ask, save
# ---------------------------------------------------------------------------
load_conf() {
	local entry name
	for entry in "${PATH_TABLE[@]}"; do IFS='|' read -r name _ <<<"$entry"; printf -v "$name" '%s' ""; done
	ASKED_FPGA=0; ASKED_SIM=0; LOG_ROOT=""; LAST_LOG_ROOT=""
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
		echo "# bringup.conf - written by bringup.sh. Edit values, or run: ./bringup.sh --reconfigure"
		echo "# ---- ASKED ----"
		for entry in "${PATH_TABLE[@]}"; do
			IFS='|' read -r name _ <<<"$entry"
			printf '%s=%q\n' "$name" "${!name}"
		done
		printf 'ASKED_FPGA=%q\nASKED_SIM=%q\n' "$ASKED_FPGA" "$ASKED_SIM"
		printf '# last log folder, offered as the default at the next run (the folder is asked every run)\nLAST_LOG_ROOT=%q\n' "$LAST_LOG_ROOT"
		echo
		echo "# ---- DERIVED (recomputed on every run, do not edit) ----"
		for name in BIN_DIR SIM_OUT SDK_EXAMPLES VCD FPGA_OPENOCD_CMD; do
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

ask_value() {  # $1 name  $2 question  $3 default
	local v def
	def=$(eval echo "\"$3\"")
	[ -n "${!1}" ] && def=${!1}
	read -e -r -p "  $2 [$def]: " v
	v=${v:-$def}
	[ "$v" = "-" ] && v=""
	printf -v "$1" '%s' "$v"
}

ensure_paths() {  # $1 = fpga|sim. First use of a mode asks all its values once; later only values that are empty (or all, with --reconfigure)
	local entry name q def kind emode need asked=0 flag=ASKED_${1^^}
	for entry in "${PATH_TABLE[@]}"; do
		IFS='|' read -r name q def kind emode <<<"$entry"
		[[ $emode == both || $emode == "$1" ]] || continue
		need=0
		[ "${RECONF:-0}" = 1 ] && need=1
		[ "$emode" = "$1" ] && [ "${!flag}" != 1 ] && need=1
		[ -z "${!name}" ] && [[ $kind != \?* ]] && need=1
		if [ $need = 1 ]; then
			[ $asked = 0 ] && { echo; say "Path setup for $1 (Enter keeps the value in brackets, - leaves it blank)"; asked=1; }
			ask_value "$name" "$q" "$def"
		fi
	done
	printf -v "$flag" '%s' 1
	[ $asked = 1 ] && { save_conf; say "saved $CONF"; }
	derive
}

# ---------------------------------------------------------------------------
# 5. Path check: PASS / FAIL per value (and where it is checked)
# ---------------------------------------------------------------------------
_res() {  # $1 PASS|FAIL|SKIP  $2 name  $3 detail
	case $1 in
		PASS) printf '  \033[32m[PASS]\033[0m %-18s %s\n' "$2" "$3" ;;
		FAIL) printf '  \033[31m[FAIL]\033[0m %-18s %s\n' "$2" "$3" ;;
		SKIP) printf '  \033[33m[SKIP]\033[0m %-18s %s\n' "$2" "$3" ;;
	esac
}

# check_one name kind value where   (where = local | target; target needs target_sh from fpga.sh)
check_one() {
	local name=$1 kind=$2 val=$3 w=$4 opt=0 q cmd base qb first
	case $kind in \?*) opt=1; kind=${kind#\?} ;; esac
	if [ -z "$val" ]; then
		[ $opt = 1 ] && { _res SKIP "$name" "(blank)"; return 0; }
		_res FAIL "$name" "empty"; return 1
	fi
	printf -v q '%q' "$val"
	case $kind in
		dir)    cmd="[ -d $q ]" ;;
		dirmk)  mkdir -p "$val" 2>/dev/null; cmd="[ -d $q ] && [ -w $q ]" ;;
		file)   cmd="[ -f $q ]" ;;
		file@*) base=${kind#file@}; printf -v qb '%q' "${!base}"; cmd="cd $qb && [ -f $q ]" ;;
		dirs)   cmd="for d in \$(echo $q | tr : ' '); do [ -d \"\$d\" ] || exit 1; done" ;;
		cmd)    first=${val%% *}; cmd="bash -ic '${CHECK_PRE:-:}; type -t $first' >/dev/null 2>&1" ;;
		*)      return 0 ;;
	esac
	if { [ "$w" = target ] && target_sh "$cmd"; } || { [ "$w" != target ] && bash -c "$cmd"; }; then
		_res PASS "$name" "$val"
	else
		_res FAIL "$name" "$val  (not found${w:+ on $w})"; return 1
	fi
}

# Extra tools every mode needs (not in the table because they are looked up on PATH)
check_tools_sim() {
	local t p bad=0
	for t in tmux make elf2hex openocd riscv64-unknown-elf-gdb; do
		p=$(PATH="$SIM_TOOLS_PATH:$PATH" command -v "$t") && _res PASS "$t" "$p" || { _res FAIL "$t" "not on PATH (fix SIM_TOOLS_PATH)"; bad=1; }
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
	if [ -n "$(target_x 'echo $DISPLAY')" ]; then _res PASS display "X window forwarding works"
	else _res FAIL display "no X display (ssh -X needs xauth on the FPGA PC, and a desktop session here)"; bad=1; fi
	return $bad
}

# check_group fpga|sim fix(0|1): list PASS/FAIL, on FAIL (fix=1) re-ask the failed values once. Returns 0 only if all PASS.
check_group() {
	local mode=$1 fix=${2:-0} round entry name q def kind emode w fails extra
	for round in 1 2; do
		fails=(); extra=0
		echo; say "Path check ($mode)"
		for entry in "${PATH_TABLE[@]}"; do
			IFS='|' read -r name q def kind emode <<<"$entry"
			[[ $emode == both || $emode == "$mode" ]] || continue
			w=local; [ "$emode" = fpga ] && w=target
			check_one "$name" "$kind" "${!name}" "$w" || fails+=("$entry")
		done
		if [ "$mode" = sim ]; then check_tools_sim || extra=1; else check_tools_fpga || extra=1; fi
		if [ ${#fails[@]} -eq 0 ] && [ $extra = 0 ]; then say "PASS - all paths resolved"; return 0; fi
		[ "$fix" = 1 ] && [ "$round" = 1 ] && [ ${#fails[@]} -gt 0 ] || break
		echo; say "Re-enter the failed values"
		for entry in "${fails[@]}"; do IFS='|' read -r name q def kind emode <<<"$entry"; ask_value "$name" "$q" "$def"; done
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
