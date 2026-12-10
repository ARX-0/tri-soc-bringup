#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# sim/save_sim.sh - copy a finished simulation (SDK build output + bin/ artifacts) into a results folder.
#
# Usage:
#   save_sim.sh --program <name> [--target <isoc|csoc|isoc_csoc>] [--name <tag>] [--force]
#
# Result layout (RESULTS_DIR/<target>_sim/<program>[_<tag>]/):
#   sdk_<program>/output/                 isoc or csoc: the whole SDK output folder
#   sdk_<program>/{isoc,csoc}_output/     isoc_csoc: only the <program>_isoc.* / <program>_csoc.* artifacts
#   bin/                                  code.mem, *.mem, rtl dumps, uart logs and the simulator 'out'
#
# Needs TRISOC_ROOT, SDK_ROOT and RESULTS_DIR (sim/sim.sh exports all three). Started by sim/sim.sh (batch mode).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=sim/sdk_common.sh
. "$HERE/sdk_common.sh"

BIN_ARTIFACTS="code.mem isoc.mem csoc.mem irtl.dump irtl.time crtl.dump crtl.time uart0_log uart1_log out"

PROGRAM=""; TARGET=isoc; TAG=""; FORCE=0
usage() { sed -n '4,14p' "$0" | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
	case $1 in
		--program) PROGRAM=${2:?}; shift ;;
		--target)  TARGET=${2:?};  shift ;;
		--name)    TAG=${2:?};     shift ;;
		--force)   FORCE=1 ;;
		-h|--help) usage; exit 0 ;;
		*)         fail "unknown option $1 (see --help)" ;;
	esac
	shift
done
[ -n "$PROGRAM" ] || fail "--program is required"
check_target "$TARGET"
require_roots
[ -n "${RESULTS_DIR:-}" ] || fail "RESULTS_DIR is not set (where results are saved)"

SAVE_NAME=$PROGRAM${TAG:+_$TAG}
RESULT_ROOT="$RESULTS_DIR/${TARGET}_sim/$SAVE_NAME"

output_dir() {  # output_dir <isoc|csoc>: the program's SDK output folder
	local dir; dir=$(sdk_build_dir "$PROGRAM" "$1")
	[ -n "$dir" ] || fail "the SDK Makefile has no entry for PROGRAM=$PROGRAM TARGET=$1"
	[ -d "$SDK_EXAMPLES/$dir/output" ] || fail "SDK output not found: $SDK_EXAMPLES/$dir/output"
	echo "$SDK_EXAMPLES/$dir/output"
}

if [ -d "$RESULT_ROOT" ]; then
	[ "$FORCE" = 1 ] || fail "result folder already exists: $RESULT_ROOT (use --force to overwrite)"
	echo "[WARN] overwriting $RESULT_ROOT"
	rm -rf -- "$RESULT_ROOT"
fi
mkdir -p "$RESULT_ROOT/bin"
info "saving to ${TARGET}_sim/$SAVE_NAME/"

echo "[1/2] SDK output"
if [ "$TARGET" = isoc_csoc ]; then
	# both builds share one output folder, so only the per-core copies (<program>_<soc>.*) are taken
	for soc in isoc csoc; do
		src=$(output_dir "$soc"); dst="$RESULT_ROOT/sdk_$PROGRAM/${soc}_output"
		mkdir -p "$dst"
		for ext in shakti o dump; do
			f="$src/${PROGRAM}_$soc.$ext"
			if [ -f "$f" ]; then cp "$f" "$dst/"; else echo "[WARN] not found: ${f##*/}"; fi
		done
	done
else
	dst="$RESULT_ROOT/sdk_$PROGRAM/output"
	mkdir -p "$dst"
	cp -r "$(output_dir "$TARGET")"/. "$dst/"
fi

echo "[2/2] simulation artifacts from $BIN_DIR"
missing=""
for a in $BIN_ARTIFACTS; do
	if [ -f "$BIN_DIR/$a" ]; then cp "$BIN_DIR/$a" "$RESULT_ROOT/bin/"; else missing+=" $a"; fi
done
[ -z "$missing" ] || echo "[WARN] not found (skipped):$missing"

echo
echo "Saved: $RESULT_ROOT"
echo "Replay without recompiling:  cd $RESULT_ROOT/bin && ./out"
