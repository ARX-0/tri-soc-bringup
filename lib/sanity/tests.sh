#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck disable=SC2034  # these globals are read by the engine and set by tests files
#
# lib/sanity/tests.sh - the tests-file API: add_test, the T_* test table and every setting a tests file may change.
# Sourced by lib/sanity/main.sh and lib/sanity/check.sh (never run on its own).
#
# A tests file (local/<name>.tests) is plain bash, sourced right after this file. It sets PACK_MARKER, calls
# add_test once per test, and may override any setting below. Guide: docs/writing-tests.md.
# Check one offline:  ./bringup.sh --check-tests local/<name>.tests

# ---------------------------------------------------------------------------
# add_test <id> <title> <kind> <folder> <ELF core 0> <ELF core 1> <rules UART0> <rules UART1> <seconds> [rules both]
#   kind     both | stress | batch | auto          (see runners.sh: run_test)
#   folder   relative to the test pack (SANITY_DIR in the profile)
#   ELFs     relative to <folder>; empty = that core does not run. batch: folders of binaries. auto: core-0 field only.
#   rules    ;-separated rule list (rules.sh). seconds: time limit (stress: total run time)
# ---------------------------------------------------------------------------
T_ID=(); T_TITLE=(); T_KIND=(); T_DIR=(); T_E0=(); T_E1=(); T_R0=(); T_R1=(); T_SECS=(); T_RA=()
add_test() {
	T_ID+=("$1"); T_TITLE+=("$2"); T_KIND+=("$3"); T_DIR+=("$4"); T_E0+=("${5:-}"); T_E1+=("${6:-}")
	T_R0+=("${7:-}"); T_R1+=("${8:-}"); T_SECS+=("${9:-}"); T_RA+=("${10:-}")
}
TEST_KINDS="both stress batch auto"

# ---------------------------------------------------------------------------
# Settings a tests file may override (defaults shown)
# ---------------------------------------------------------------------------
PACK_MARKER=""             # REQUIRED: a folder name inside the test pack; used to find the pack on the FPGA PC
STRESS_MINUTES=10          # default answer to "minutes per stress test?" (asked at each run; 0 = until you stop it)
RUN_SECS=$((STRESS_MINUTES * 60))   # for the seconds field of stress tests; recompute it if you change STRESS_MINUTES
ST_FIRST=60                # stress: seconds core 0 runs alone before it is stopped
ST_SECOND=60               # stress: seconds core 1 runs alone before core 0 is restarted
BATCH_TIMEOUT=30           # batch: convenience for the seconds field (longest wait per binary)
BATCH_GLOB='*.shakti'      # batch: which files in a batch folder are binaries
QUIET_SECS=5               # batch: a binary is done once its UART printed something, then nothing new for this long
EARLY_GRACE=3              # both: keep listening this long after every has/min rule is met
TOHOST_POLL=3              # tohost= rule: how often the core is halted to read its tohost word (seconds)
STALL_LINES=2000           # tag: rule - this core's last line must be within the last STALL_LINES lines of the text
PROGRESS_MIN=0             # progress= rule: a shorter run that misses only progress rules is INCOMPLETE, not FAIL
SEQ_ORDER="1 0"            # single shared UART: order the cores run in (1 = C-Class, 0 = I-Class)
SCAN_WIN=${SCAN_WIN:-4}    # UART AUTO search: seconds each core's beacon runs per baud step
SCAN_ELF0=""               # UART AUTO search: beacon ELF for core 0 (path inside the pack; empty = first 'both' test)
SCAN_ELF1=""               # UART AUTO search: beacon ELF for core 1
CORE0_ENTRY_RX='^0x0*[89ab][0-9a-f]{8}$'   # auto kind: ELF entry addresses that belong to core 0 (0x8_0000_0000..0xB_FFFF_FFFF)
CORE1_ENTRY_RX='^0x0*[c-f][0-9a-f]{8}$'    # auto kind: ELF entry addresses that belong to core 1 (0xC_0000_0000..0xF_FFFF_FFFF)

# ---------------------------------------------------------------------------
# Small helpers used everywhere in the engine
# ---------------------------------------------------------------------------
cname() { [ "$1" = 0 ] && echo I-Class || echo C-Class; }   # cname <0|1>: core name
conly() { [ "${CORES:-both}" = c ]; }                         # single-core bitstream: C-Class only, no I-Class anywhere
