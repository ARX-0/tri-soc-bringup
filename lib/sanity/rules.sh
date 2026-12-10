#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# lib/sanity/rules.sh - pass/fail rules: parse, validate and judge UART text against them.
# Part of the sanity engine; sourced by lib/sanity/main.sh (never run on its own).

#
# A rule list is joined with ';'. Every REGEX is an extended regex (grep -E) matched line by line.
#   has:REGEX         at least one line matches
#   none:REGEX        no line matches
#   count=N:REGEX     exactly N lines match (the test then always runs its full time)
#   min=N:REGEX       at least N lines match
#   progress=N:REGEX  like min=N, but a run shorter than PROGRESS_MIN minutes that misses only these is INCOMPLETE
#   tag:REGEX         this core's own lines on a shared UART: at least one, and still printing near the end (STALL_LINES)
#   tohost=N          riscv-tests style: GDB reads the ELF's tohost word; N = pass value (usually 1)
RULE_KINDS="has none count min progress tag tohost"

# rule_split <rule>: sets R_KIND, R_N (number or '') and R_RX (regex) for one rule
rule_split() {
	local head=${1%%:*}
	R_RX=${1#*:}; R_KIND=${head%%=*}; R_N=${head#*=}
	[ "$R_N" = "$head" ] && R_N=""
	[ "$R_KIND" = tohost ] && R_RX=""
	return 0
}

# rule_check <rule>: 0 when the rule is well formed; RC_MSG says what is wrong otherwise (used by --check-tests)
rule_check() {
	RC_MSG=""
	rule_split "$1"
	case " $RULE_KINDS " in *" $R_KIND "*) ;; *) RC_MSG="unknown rule kind '$R_KIND' (use: $RULE_KINDS)"; return 1 ;; esac
	case $R_KIND in
		tohost) [[ $R_N =~ ^[0-9]+$ ]] || { RC_MSG="'$1': write tohost=N, e.g. tohost=1"; return 1; } ;;
		count|min|progress)                                 # no number = 1
		        [ -z "$R_N" ] || [[ $R_N =~ ^[0-9]+$ ]] || { RC_MSG="'$1': '$R_N' is not a number"; return 1; } ;;
		*) [ -z "$R_N" ] || { RC_MSG="'$1': $R_KIND takes no number"; return 1; } ;;
	esac
	if [ "$R_KIND" = tohost ]; then [[ $1 == tohost=* && $1 != *:* ]] || { RC_MSG="'$1': write tohost=N (no regex)"; return 1; }; return 0; fi
	if [[ $1 != *:* ]] || [ -z "$R_RX" ]; then RC_MSG="'$1': needs a regex after ':'"; return 1; fi
	grep -E -- "$R_RX" </dev/null >/dev/null 2>&1; [ $? -ne 2 ] || { RC_MSG="'$1': invalid regex"; return 1; }
	return 0
}

judge() {  # judge <rules> <slice-file> [pos]  -> 0 when every rule holds (pos = only has/min rules); JMSG says what failed
	# JPROG=1 when the only failed rules were progress= rules (finish_judge may then call it INCOMPLETE)
	local rules=$1 f=$2 only=${3:-} r rx kind n c ok bad=0 hard=0 RS last tot
	JMSG=""; JPROG=0
	IFS=';' read -ra RS <<<"$rules"
	for r in "${RS[@]}"; do
		[ -n "$r" ] || continue
		rule_split "$r"; kind=$R_KIND; n=$R_N; rx=$R_RX
		[ "$kind" = tohost ] && continue                        # read from memory, not UART text (see tohost_wait)
		[ "$only" = pos ] && [[ $kind == none || $kind == count ]] && continue
		c=$(grep -cE -- "$rx" "$f" 2>/dev/null); c=${c:-0}
		case $kind in
			has)   ok=0; [ "$c" -ge 1 ] && ok=1 ;;
			none)  ok=0; [ "$c" -eq 0 ] && ok=1 ;;
			count) ok=0; [ "$c" -eq "${n:-1}" ] && ok=1 ;;
			min|progress) ok=0; [ "$c" -ge "${n:-1}" ] && ok=1 ;;
			tag)   # this core's own lines on a shared UART: at least one, and still printing near the end
			       if [ "$c" -eq 0 ]; then ok=0
			       elif [ "$only" = pos ]; then ok=1
			       else
			           last=$(grep -nE -- "$rx" "$f" | tail -n 1 | cut -d: -f1); tot=$(grep -c '' "$f")
			           if [ $(( tot - last )) -gt "$STALL_LINES" ]; then
			               bad=1; hard=1; JMSG+="${JMSG:+; }stopped printing: its last line ($rx) is line $last of $tot"; continue
			           fi
			           ok=1
			       fi ;;
			*)     ok=0; JMSG+="${JMSG:+; }unknown rule '$r'"; bad=1; hard=1; continue ;;
		esac
		if [ $ok = 0 ]; then
			bad=1; [ "$kind" = progress ] || hard=1; JMSG+="${JMSG:+; }$r (found $c)"
			[ "$kind" = none ] && JMSG+=" e.g. '$(grep -m1 -E -- "$rx" "$f" | cut -c1-60)'"
			if [ "$kind" = has ] && [[ $rx =~ ^\^([^:^$]+:) ]]; then   # ^Label :value - show what was printed for that label
				local got; got=$(grep -m1 -F -- "${BASH_REMATCH[1]}" "$f" | tr -d '\r' | cut -c1-60)
				JMSG+=" - got '${got:-nothing}'"
			fi
		fi
	done
	[ $bad = 1 ] && [ $hard = 0 ] && JPROG=1
	return $bad
}
has_exact() { [[ $1 == *count=* || $2 == *count=* ]]; }   # an exact-count rule needs the whole window
tohost_want() { grep -oE '(^|;)tohost=[0-9]+' <<<"$1" | head -n 1 | sed 's/.*=//'; }   # expected value from a rule string, or ''

brief() {  # brief <slice> <elf> [rules]: short output as text ('PP'), longer output as a line count, '-' when that core did not run
	[ -n "$2" ] || { echo "-"; return; }
	local n t
	t=$(grep -oE '(^|;)tag:[^;]*' <<<"${3:-}" | head -n 1 | sed 's/^;*tag://')
	[ -n "$t" ] && { echo "$(grep -cE -- "$t" "$1") own lines"; return; }   # shared UART: count only this core's lines
	n=$(wc -c < "$1")
	if [ "$n" -le 40 ]; then printf "'%s'" "$(tr '\n' ' ' < "$1" | sed 's/ *$//')"; else echo "$(grep -c '' "$1") lines"; fi
}

