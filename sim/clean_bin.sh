#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# sim/clean_bin.sh - delete the artifacts a simulation run leaves in $TRISOC_ROOT/bin (frees GBs of disk).
#
# Usage: TRISOC_ROOT=/path/to/trisoc sim/clean_bin.sh      (sim/sim.sh menu 4 runs it for you)
#
# Deletes: code.mem isoc.mem csoc.mem, the RTL dumps, uart logs, rtl.stats, signature and logs/vlt_dump.vcd.
# Keeps:   the simulator 'out' and everything else.
set -euo pipefail
[ -d "${TRISOC_ROOT:-/nonexistent}/bin" ] || { echo "[FAIL] TRISOC_ROOT is not set or has no bin/" >&2; exit 1; }
BIN_DIR="$TRISOC_ROOT/bin"

FILES="code.mem isoc.mem csoc.mem irtl.dump irtl.time crtl.dump crtl.time uart0_log uart1_log rtl.stats signature logs/vlt_dump.vcd"
echo "Removing simulation artifacts from $BIN_DIR ..."
n=0
for f in $FILES; do
	[ -e "$BIN_DIR/$f" ] || continue
	rm -f -- "$BIN_DIR/$f"; echo "  removed $f"; n=$((n + 1))
done
echo "Done: $n file(s) removed."
