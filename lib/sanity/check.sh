#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# lib/sanity/check.sh - validate a sanity tests file offline: no FPGA, no ssh, nothing is run.
#
#   ./bringup.sh --check-tests <file>
#
# Checks PACK_MARKER, test ids (set, unique, safe characters), kinds, the ELF / folder fields each kind needs,
# the seconds field and every rule (kind, number, regex). Prints one line per test and exits 1 on any error.
# It cannot know whether the ELFs exist on the FPGA PC - that is checked when the test runs.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/sanity/tests.sh
. "$ROOT/lib/sanity/tests.sh"
# shellcheck source=lib/sanity/rules.sh
. "$ROOT/lib/sanity/rules.sh"

FILE=${1:-}
[ -n "$FILE" ] || { echo "usage: ./bringup.sh --check-tests <tests file>" >&2; exit 2; }
[ -f "$FILE" ] || { echo "no such file: $FILE" >&2; exit 2; }

ERRORS=0; WARNINGS=0
err()  { ERRORS=$((ERRORS + 1));   MSGS+=("ERROR  $1"); }
warn() { WARNINGS=$((WARNINGS + 1)); MSGS+=("warn   $1"); }

# check_rules <label> <rule list>: every rule must parse
check_rules() {
	local r RS
	IFS=';' read -ra RS <<<"$2"
	for r in "${RS[@]}"; do
		[ -n "$r" ] || continue
		rule_check "$r" || err "$1: $RC_MSG"
	done
}

# Source the file the same way the engine does. Errors in the file itself (bash syntax) stop here.
if ! bash -n "$FILE" 2>"${TMPDIR:-/tmp}/check_tests.$$"; then
	echo "bash syntax error in $FILE:"; sed 's/^/  /' "${TMPDIR:-/tmp}/check_tests.$$"; rm -f "${TMPDIR:-/tmp}/check_tests.$$"; exit 1
fi
rm -f "${TMPDIR:-/tmp}/check_tests.$$"
# shellcheck disable=SC1090
. "$FILE"

echo "Checking $FILE"
echo
[ -n "$PACK_MARKER" ] || { echo "  ERROR  PACK_MARKER is not set (a folder name inside your test pack)"; ERRORS=$((ERRORS + 1)); }
[ "${#T_ID[@]}" -gt 0 ] || { echo "  ERROR  no add_test lines"; exit 1; }
[[ $PROGRESS_MIN =~ ^[0-9]+$ ]] || { echo "  ERROR  PROGRESS_MIN must be a number of minutes"; ERRORS=$((ERRORS + 1)); }
[[ $SEQ_ORDER =~ ^[01]( [01])?$ ]] || { echo "  ERROR  SEQ_ORDER must be '1 0', '0 1', '0' or '1'"; ERRORS=$((ERRORS + 1)); }

declare -A SEEN
printf '  %-3s %-32s %-7s %s\n' "#" "id" "kind" "result"
for i in "${!T_ID[@]}"; do
	MSGS=(); e0=$ERRORS
	id=${T_ID[i]}; kind=${T_KIND[i]}; secs=${T_SECS[i]}
	[ -n "$id" ] || err "empty id"
	[[ $id =~ ^[A-Za-z0-9_.-]*$ ]] || err "id '$id': use only letters, digits, _ . -"
	[ -n "${SEEN[$id]:-}" ] && err "id '$id' is used twice (also test ${SEEN[$id]})"
	SEEN[$id]=$((i + 1))
	[ -n "${T_TITLE[i]}" ] || warn "no title"
	case " $TEST_KINDS " in *" $kind "*) ;; *) err "unknown kind '$kind' (use: $TEST_KINDS)" ;; esac
	[[ $secs =~ ^[0-9]+$ ]] || err "seconds field '$secs' is not a number"
	case $kind in
		both|stress)
			[ -n "${T_E0[i]}${T_E1[i]}" ] || warn "no ELF for either core - the test is SKIPPED when it runs"
			[ -n "${T_E0[i]}" ] && [ -z "${T_R0[i]}" ] && warn "core 0 runs but has no UART0 rules (it always passes)"
			[ -n "${T_E1[i]}" ] && [ -z "${T_R1[i]}" ] && warn "core 1 runs but has no UART1 rules (it always passes)" ;;
		batch)
			[ -n "${T_E0[i]}${T_E1[i]}" ] || err "batch needs a folder of binaries for at least one core" ;;
		auto)
			[ -n "${T_E0[i]}" ] || err "auto needs the ELF in the core-0 field"
			[ -z "${T_E1[i]}" ] || warn "auto ignores the core-1 ELF field"
			[ -n "${T_R0[i]}" ] || warn "auto takes its rules from the UART0 field, which is empty" ;;
	esac
	[ -n "${T_DIR[i]}" ] || warn "folder field is empty (ELFs are looked up in the pack root)"
	check_rules "UART0 rules" "${T_R0[i]}"
	check_rules "UART1 rules" "${T_R1[i]}"
	check_rules "both-UART rules" "${T_RA[i]}"
	if [ "$ERRORS" = "$e0" ]; then res="OK"; else res="ERROR"; fi
	printf '  %-3s %-32s %-7s %s\n' "$((i + 1))" "$id" "$kind" "$res"
	for m in "${MSGS[@]}"; do printf '        %s\n' "$m"; done
done
echo
echo "${#T_ID[@]} test(s), $ERRORS error(s), $WARNINGS warning(s)"
[ "$ERRORS" = 0 ]
