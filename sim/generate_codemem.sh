#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# sim/generate_codemem.sh - build bin/code.mem (the simulator's program memory) from program ELFs.
#
# Usage:
#   generate_codemem.sh --program <name> --target <isoc|csoc|isoc_csoc>
#   generate_codemem.sh --target <...> [--isoc-appln <elf>] [--csoc-appln <elf>]     (explicit ELF paths)
#
# Targets:
#   isoc        isoc.mem from the I-Class ELF; code.mem = isoc.mem without the C-Class window (lines START..END)
#   csoc        csoc.mem from the C-Class ELF; code.mem = csoc.mem (it already fills the whole address space)
#   isoc_csoc   both; code.mem = isoc.mem with the C-Class window START..END taken from csoc.mem
#
# Needs TRISOC_ROOT, SDK_ROOT (see sim/sdk_common.sh) and elf2hex on PATH. Started by sim/sim.sh (batch mode).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=sim/sdk_common.sh
. "$HERE/sdk_common.sh"

# Memory layout: elf2hex <width bytes> <depth lines> <elf> <base address>. One line = 16 bytes.
HEX_WIDTH=16
HEX_DEPTH=134217728          # lines in a .mem file (2 GiB / 16 B)
HEX_BASE=2147483648          # 0x8000_0000: address of line 1
START_LINE=117440513         # first line of the C-Class window in code.mem
END_LINE=134217728           # last line of the C-Class window

PROGRAM=""; TARGET=""; ISOC_ELF=""; CSOC_ELF=""
usage() { sed -n '4,15p' "$0" | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
	case $1 in
		--program)    PROGRAM=${2:?}; shift ;;
		--target)     TARGET=${2:?};  shift ;;
		--isoc-appln) ISOC_ELF=${2:?}; shift ;;
		--csoc-appln) CSOC_ELF=${2:?}; shift ;;
		-h|--help)    usage; exit 0 ;;
		*)            fail "unknown option $1 (see --help)" ;;
	esac
	shift
done
[ -n "$TARGET" ] || fail "--target is required (see --help)"
check_target "$TARGET"
require_roots
command -v elf2hex >/dev/null || fail "elf2hex not on PATH"

resolve_elf() {  # resolve_elf <isoc|csoc> <explicit path or ''>: ELF path for that core
	local soc=$1 given=$2 dir
	if [ -n "$given" ]; then echo "$given"; return; fi
	[ -n "$PROGRAM" ] || fail "--program (or --$soc-appln) is required"
	dir=$(sdk_build_dir "$PROGRAM" "$soc")
	[ -n "$dir" ] || fail "the SDK Makefile has no entry for PROGRAM=$PROGRAM TARGET=$soc"
	echo "$SDK_EXAMPLES/$dir/output/$PROGRAM.shakti"
}

to_mem() {  # to_mem <elf> <out.mem>: elf2hex into a temp file first, so a failure never leaves a half-written .mem
	[ -f "$1" ] || fail "ELF not found: $1"
	echo "Generating $(basename "$2") from $1 ..."
	elf2hex "$HEX_WIDTH" "$HEX_DEPTH" "$1" "$HEX_BASE" > "$2.tmp" || { rm -f "$2.tmp"; fail "elf2hex failed for $1"; }
	mv -f "$2.tmp" "$2"
}

splice() {  # splice <base.mem> <window.mem|''> <out.mem>: base outside START..END, window (or nothing) inside
	local out=$3
	echo "Generating $(basename "$out") ..."
	{
		sed -n "1,$((START_LINE - 1))p" "$1"
		[ -z "$2" ] || sed -n "${START_LINE},${END_LINE}p" "$2"
		sed -n "$((END_LINE + 1)),\$p" "$1"
	} > "$out.tmp"
	mv -f "$out.tmp" "$out"
}

info "target $TARGET"
case $TARGET in
	isoc)
		to_mem "$(resolve_elf isoc "$ISOC_ELF")" "$BIN_DIR/isoc.mem"
		splice "$BIN_DIR/isoc.mem" "" "$BIN_DIR/code.mem" ;;
	csoc)
		to_mem "$(resolve_elf csoc "$CSOC_ELF")" "$BIN_DIR/csoc.mem"
		cp -f "$BIN_DIR/csoc.mem" "$BIN_DIR/code.mem" ;;
	isoc_csoc)
		to_mem "$(resolve_elf isoc "$ISOC_ELF")" "$BIN_DIR/isoc.mem"
		to_mem "$(resolve_elf csoc "$CSOC_ELF")" "$BIN_DIR/csoc.mem"
		splice "$BIN_DIR/isoc.mem" "$BIN_DIR/csoc.mem" "$BIN_DIR/code.mem" ;;
esac
echo "code.mem generated: $BIN_DIR/code.mem"
