#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck disable=SC2034  # library: its globals are used by the scripts that source it
#
# sim/sdk_common.sh - helpers shared by sim/sim.sh, sim/generate_codemem.sh and sim/save_sim.sh. Source it.
#
# Needs TRISOC_ROOT and SDK_ROOT in the environment (sim.sh exports them from local/bringup.conf).
# Run the helper scripts by hand like this:
#   TRISOC_ROOT=/path/to/trisoc SDK_ROOT=/path/to/trisoc_sdk ./sim/generate_codemem.sh --program hello --target csoc

SIM_TARGETS="isoc csoc isoc_csoc"     # isoc = I-Class only, csoc = C-Class only, isoc_csoc = both cores

fail() { echo "[FAIL] $*" >&2; exit 1; }
info() { echo "[INFO] $*"; }

require_roots() {  # TRISOC_ROOT / SDK_ROOT must point at real folders
	[ -d "${TRISOC_ROOT:-/nonexistent}" ] || fail "TRISOC_ROOT is not set or not a folder (it holds bin/)"
	[ -d "${SDK_ROOT:-/nonexistent}/software/examples" ] || fail "SDK_ROOT is not set or has no software/examples"
	BIN_DIR="$TRISOC_ROOT/bin"
	SDK_EXAMPLES="$SDK_ROOT/software/examples"
}

check_target() {  # check_target <target>
	case " $SIM_TARGETS " in *" $1 "*) ;; *) fail "invalid target '$1' (use: $SIM_TARGETS)" ;; esac
}

# sdk_build_dir <program> <isoc|csoc>: the program's folder below software/examples, as the SDK Makefile knows it
# (asks 'make -n ... finish' where it would cd). Prints nothing when the Makefile does not know the program.
sdk_build_dir() {
	(cd "$SDK_EXAMPLES" && make -n --no-print-directory PROGRAM="$1" TARGET="$2" finish 2>/dev/null \
		| grep '^cd ' | head -n 1 | sed 's|^cd ||; s| &&.*||') || true
}
