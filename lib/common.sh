#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck disable=SC2034  # library: its globals are used by the scripts that source it
#
# lib/common.sh - shared helpers for every bringup script. Source it, do not run it.
#
#   . "$ROOT/lib/common.sh"
#
# Provides
#   ROOT, LOCAL, CONF        repo folder, the git-ignored local/ folder, local/bringup.conf
#   say / die / ask helpers  coloured messages, fatal errors (DIE_HOOK runs first when set)
#   load_conf / save_conf    tool paths from local/bringup.conf (PATH_TABLE in lib/finder.sh)
#   load_host_conf           per-FPGA-PC tool paths in local/hosts/<user@host>.conf
#   ask_log_root             the log folder, asked every run
#   new_session / status     dated session folders and their status.log
#   label / pane_wrap / tmux_look   tmux pane helpers
# and sources lib/finder.sh (tool search, path check).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOCAL="$ROOT/local"                 # everything machine-specific; git-ignored
CONF="$LOCAL/bringup.conf"          # tool paths picked by you (written by save_conf)
HOSTS_DIR="$LOCAL/hosts"            # FPGA tool paths, one file per FPGA PC
PROFILE_DIR="$LOCAL/profiles"       # .mc profiles (lib/profiles.sh)

# ---------------------------------------------------------------------------
# Constants used by more than one script. Change them here, nowhere else.
# ---------------------------------------------------------------------------
GDB_PORT_I=3333                     # OpenOCD GDB port of core 0 (I-Class, hart 0)
GDB_PORT_C=3334                     # OpenOCD GDB port of core 1 (C-Class, hart 1)
OCD_TELNET_PORT=4444                # OpenOCD telnet port
OCD_TCL_PORT=6666                   # OpenOCD TCL port
KEEP_SESSIONS=30                    # dated session folders kept per mode (fpga/sim); 0 = keep all

# ---------------------------------------------------------------------------
# Messages and small helpers
# ---------------------------------------------------------------------------
DIE_HOOK=""                         # optional function name run (with the message) before die exits
say()  { printf '\033[1;36m[bringup]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[bringup]\033[0m %s\n' "$*"; }
die()  {
	[ -n "$DIE_HOOK" ] && "$DIE_HOOK" "$*"
	printf '\033[1;31m[bringup] ERROR:\033[0m %s\n' "$*" >&2
	exit 1
}
has_val() { [ -n "${!1}" ] && [ "${!1}" != NONE ]; }     # has_val <var>: set and not skipped (NONE)
port_up() { ss -ltn 2>/dev/null | grep -q ":$1 "; }      # port_up <tcp port>: something listens on it here
free_gb() { df --output=avail -BG "$HOME" | tail -1 | tr -dc 0-9; }   # free space in $HOME, whole GB

# ask_yn <question> <y|n default>: true for yes. Non-interactive input takes the default.
ask_yn() {
	local a def=$2
	read -r -p "  $1 [$([ "$def" = y ] && echo Y/n || echo y/N)] " a || a=$def
	a=${a:-$def}
	[[ $a =~ ^[Yy] ]]
}

# ---------------------------------------------------------------------------
# Derived paths: computed from the picked values, never asked, never saved
# ---------------------------------------------------------------------------
derive() {
	local t d
	SIM_SCRIPTS_DIR=$ROOT/sim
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
		# shellcheck disable=SC2153  # FPGA_OPENOCD_CFG comes from PATH_TABLE / load_conf
		FPGA_OPENOCD_CMD="sudo ./$(basename "$FPGA_OPENOCD_BIN") -f $FPGA_OPENOCD_CFG"
	fi
	SIM_TOOLS_PATH=""                 # folders of the SIM tools, put in front of PATH by sim.sh
	for t in "$SIM_GCC" "$SIM_ELF2HEX" "$SIM_OPENOCD" "$SIM_GDB"; do
		[ -n "$t" ] || continue
		d=$(dirname "$t")
		case ":$SIM_TOOLS_PATH:" in *":$d:"*) ;; *) SIM_TOOLS_PATH=${SIM_TOOLS_PATH:+$SIM_TOOLS_PATH:}$d ;; esac
	done
}

# ---------------------------------------------------------------------------
# local/bringup.conf: load and save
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
	local entry name
	mkdir -p "$LOCAL"
	{
		echo "# local/bringup.conf - written by bringup.sh. Absolute paths found by the script and picked by you."
		echo "# Edit a value by hand, or run ./bringup.sh --reconfigure to search again. NONE = skipped on purpose."
		for entry in "${PATH_TABLE[@]}"; do
			IFS='|' read -r name _ <<<"$entry"
			printf '%s=%q\n' "$name" "${!name}"
		done
		echo "# last log folder, offered as the default next time (the folder is asked every run)"
		printf 'LAST_LOG_ROOT=%q\n' "$LAST_LOG_ROOT"
	} > "$CONF"
	save_host_conf
	derive
}

# ---------------------------------------------------------------------------
# Per-FPGA-PC tool paths: local/hosts/<user@host>.conf (or local.conf for this PC).
# Switching between FPGA PCs then asks nothing; bringup.conf keeps the last used set.
# ---------------------------------------------------------------------------
HOST_KEYS="FPGA_OPENOCD_BIN FPGA_OPENOCD_CFG FPGA_GDB_BIN FPGA_ENV_SCRIPT FPGA_MOUNT_CMD"
HOST_KEY=""                          # set by load_host_conf once the FPGA PC is known

load_host_conf() {  # load_host_conf <user@host|local>
	local f="$HOSTS_DIR/$1.conf" k
	HOST_KEY=$1
	for k in $HOST_KEYS; do printf -v "$k" '%s' ""; done
	if [ -f "$f" ]; then
		# shellcheck disable=SC1090
		. "$f"
		say "tool paths for $1 (local/hosts/$1.conf)"
	else
		say "first run on $1 - its tool paths are searched and saved in local/hosts/$1.conf"
	fi
	derive
}

save_host_conf() {
	[ -n "$HOST_KEY" ] || return 0
	local k
	mkdir -p "$HOSTS_DIR"
	{
		echo "# FPGA tool paths on $HOST_KEY - written by bringup; edit by hand or run ./bringup.sh --reconfigure"
		for k in $HOST_KEYS; do printf '%s=%q\n' "$k" "${!k}"; done
	} > "$HOSTS_DIR/$HOST_KEY.conf"
}

ask_log_root() {  # asked every run: where the dated session folder goes
	local v def=${LAST_LOG_ROOT:-$HOME/bringup_logs}
	while :; do
		read -e -r -p "  Log folder (a dated subfolder is created inside) [$def]: " v || die "input closed"
		v=${v:-$def}; v=${v/#\~/$HOME}
		mkdir -p "$v" 2>/dev/null && [ -w "$v" ] && break
		echo "  cannot write to $v - try another folder"
	done
	LOG_ROOT=$(cd "$v" && pwd); LAST_LOG_ROOT=$LOG_ROOT
	save_conf
}

# ---------------------------------------------------------------------------
# Dated session folders (same layout for FPGA and SIM)
# ---------------------------------------------------------------------------

# new_session <root> <fpga|sim>: creates <root>/YYYYmmdd-HHMMSS, points <root>/latest at it, prints its path,
# and remembers it in /tmp/bringup-<mode>-$USER.state (read by 'stop'). Keeps the newest KEEP_SESSIONS folders.
new_session() {
	local d old
	mkdir -p "$1"
	if [ "$KEEP_SESSIONS" -gt 0 ]; then
		# newest first; skip KEEP_SESSIONS-1 of them (the new one makes KEEP_SESSIONS), delete the rest
		find "$1" -mindepth 1 -maxdepth 1 -type d -name '20[0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]' -printf '%T@ %p\n' \
			| sort -rn | tail -n +"$KEEP_SESSIONS" | cut -d' ' -f2- | while read -r old; do rm -rf -- "$old"; done
	fi
	d=$1/$(date +%Y%m%d-%H%M%S)
	mkdir -p "$d" && ln -sfn "$d" "$1/latest"
	echo "$d" > "/tmp/bringup-$2-$USER.state"
	echo "$d"
}

status() { echo "$(date '+%F %T') $2" >> "$1/status.log"; }   # status <session folder> <text>

# ---------------------------------------------------------------------------
# tmux helpers
# ---------------------------------------------------------------------------
label() {  # label <pane id> <title> <bg colour> <log name> <session folder>: title, tint, ANSI-stripped log
	tmux set-option -p -t "$1" @name "$2"
	tmux select-pane -t "$1" -P "bg=$3"
	tmux pipe-pane -o -t "$1" "sed -u -e 's/\\x1b\\[[0-9;?]*[a-zA-Z]//g' -e 's/\\r//g' >> '$5/$4.log'"
}

pane_wrap() {  # pane_wrap <session folder> <command...>: the pane waits for <folder>/.ready, so its log misses nothing
	local d=$1; shift
	printf 'bash -c %q' "until [ -e $(printf '%q' "$d/.ready") ]; do sleep 0.2; done; $*"
}

tmux_look() {  # tmux_look <window>: titles on pane borders, dead panes stay readable
	tmux set-option -w -t "$1" pane-border-status top
	tmux set-option -w -t "$1" pane-border-format " #[bold]#{@name} "
	tmux set-option -w -t "$1" remain-on-exit on
}

# shellcheck source=lib/finder.sh
. "$ROOT/lib/finder.sh"
