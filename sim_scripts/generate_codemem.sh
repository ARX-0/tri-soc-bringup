#!/bin/bash
# =============================================================================
# generate_codemem.sh — TriSoC Code Memory Generator
# Location  : ~/TriSoC_Sim/trisoc/sim_scripts/generate_codemem.sh
#
# Generates code.mem for simulation based on target:
#
#   isoc       → isoc.mem only → code.mem is isoc.mem (with line range passthrough)
#   csoc       → csoc.mem only → code.mem is csoc.mem (full file)
#   isoc_csoc  → both mems    → code.mem splices csoc into isoc at START_LINE:END_LINE
#
# Usage:
#   ./generate_codemem.sh [--program <name>] [--target <isoc|csoc|isoc_csoc>]
#                         [--isoc-appln <path>] [--csoc-appln <path>]
#   -h|--help
#
# --isoc-appln / --csoc-appln override path resolution per-soc.
# For isoc_csoc these flags allow passing different .shakti paths per core.
# =============================================================================

# ─── Configuration ────────────────────────────────────────────────────────────
START_LINE=117440513
END_LINE=134217728

# ─── Anchor to script location ────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# ─── Paths (wdt_port_bundle copy: resolved to this machine; override with env vars) ───
TRISOC_ROOT="${TRISOC_ROOT:-$HOME/Documents/NSM/trisoc}"
SDK_ROOT="${SDK_ROOT:-$HOME/Documents/NSM/trisoc_sdk}"
BIN_DIR="$TRISOC_ROOT/bin"
RESULTS_DIR="${RESULTS_DIR:-$HOME/Documents/NSM/logs/sim_results}"

# ─── Defaults ─────────────────────────────────────────────────────────────────
PROGRAM="gpt_pwmall"
TARGET="isoc"
ISOC_APPLN_OVERRIDE=""   # per-soc path overrides
CSOC_APPLN_OVERRIDE=""

CSOC_MEM="csoc.mem"
ISOC_MEM="isoc.mem"
CODE_MEM="code.mem"

# ─── Argument Parser ──────────────────────────────────────────────────────────
while [[ "$#" -gt 0 ]]; do
    case $1 in
        --program)     PROGRAM="$2";              shift ;;
        --target)      TARGET="$2";               shift ;;
        --isoc-appln)  ISOC_APPLN_OVERRIDE="$2";  shift ;;  # isoc .shakti override
        --csoc-appln)  CSOC_APPLN_OVERRIDE="$2";  shift ;;  # csoc .shakti override
        --appln)
            # Legacy single-target override — applies to whichever soc is active
            ISOC_APPLN_OVERRIDE="$2"
            CSOC_APPLN_OVERRIDE="$2"
            shift ;;
        -h|--help)
            echo ""
            echo "Usage: $0 [--program <name>] [--target <isoc|csoc|isoc_csoc>]"
            echo "          [--isoc-appln <path>] [--csoc-appln <path>]"
            echo ""
            echo "Targets:"
            echo "  isoc        Generate isoc.mem → code.mem (isoc program only)"
            echo "  csoc        Generate csoc.mem → code.mem (csoc program only)"
            echo "  isoc_csoc   Generate both, splice csoc into isoc at START_LINE:END_LINE"
            echo ""
            echo "  --isoc-appln <path>   Override resolved isoc .shakti path"
            echo "  --csoc-appln <path>   Override resolved csoc .shakti path"
            echo ""
            exit 0 ;;
        *)
            echo "[FAIL] Unknown parameter: $1"
            exit 1 ;;
    esac
    shift
done

# ─── Validate target ──────────────────────────────────────────────────────────
if [[ "$TARGET" != "isoc" && "$TARGET" != "csoc" && "$TARGET" != "isoc_csoc" ]]; then
    echo "[FAIL] Invalid target: $TARGET"
    echo "       Must be one of: isoc, csoc, isoc_csoc"
    exit 1
fi

# ─── Helper: resolve .shakti path for a given soc ─────────────────────────────
# Sets RESOLVED_APPLN in caller scope.
resolve_appln() {
    local soc="$1"
    local override="$2"

    if [[ -n "$override" ]]; then
        RESOLVED_APPLN="$override"
        return
    fi

    local filepath
    filepath=$(cd "$SDK_ROOT/software/examples" && \
        make -n --no-print-directory PROGRAM="$PROGRAM" TARGET="$soc" finish 2>/dev/null \
        | grep "^cd " | head -1 \
        | sed "s|^cd ||; s| &&.*||")

    if [[ -z "$filepath" ]]; then
        echo "[FAIL] Could not resolve filepath for PROGRAM=$PROGRAM TARGET=$soc."
        echo "       Check that '$PROGRAM' has an entry in the SDK Makefile for target '$soc'."
        exit 1
    fi

    RESOLVED_APPLN="$SDK_ROOT/software/examples/$filepath/output/${PROGRAM}.shakti"
}

# ─── isoc target ──────────────────────────────────────────────────────────────
if [[ "$TARGET" == "isoc" ]]; then

    resolve_appln "isoc" "$ISOC_APPLN_OVERRIDE"
    ISOC_APPLN="$RESOLVED_APPLN"
    echo "[INFO] Target  : isoc"
    echo "[INFO] .shakti : $ISOC_APPLN"
    [[ ! -f "$ISOC_APPLN" ]] && { echo "[FAIL] .shakti not found: $ISOC_APPLN"; exit 1; }

    # 1. Generate csoc.mem
    #echo "Generating csoc.mem..."
    #elf2hex 16 134217728 "$CSOC_APPLN" 2147483648 > "$BIN_DIR/$CSOC_MEM"

    # 2. Generate isoc.mem
    echo "Generating isoc.mem..."
    elf2hex 16 134217728 "$ISOC_APPLN" 2147483648 > "$BIN_DIR/$ISOC_MEM"
    [[ $? -ne 0 ]] && { echo "[FAIL] elf2hex failed."; exit 1; }

    # 3. Replace line range in isoc.mem using csoc.mem → code.mem
    echo "Generating code.mem with replaced line range..."

    # Step A: print lines before START_LINE
    sed -n "1,$((START_LINE - 1))p" "$BIN_DIR/$ISOC_MEM" > "$BIN_DIR/$CODE_MEM"

    # Step B: insert replaced block from csoc.mem
    # WARNING: $CSOC_MEM is currently unbound. This will evaluate to "bin/" and crash.
    #sed -n "${START_LINE},${END_LINE}p" "$BIN_DIR/$CSOC_MEM" >> "$BIN_DIR/$CODE_MEM"

    # Step C: append the rest of isoc.mem after END_LINE
    sed -n "$((END_LINE + 1)),\$p" "$BIN_DIR/$ISOC_MEM" >> "$BIN_DIR/$CODE_MEM"

# ─── csoc target ──────────────────────────────────────────────────────────────
elif [[ "$TARGET" == "csoc" ]]; then

    resolve_appln "csoc" "$CSOC_APPLN_OVERRIDE"
    CSOC_APPLN="$RESOLVED_APPLN"
    echo "[INFO] Target  : csoc"
    echo "[INFO] .shakti : $CSOC_APPLN"
    [[ ! -f "$CSOC_APPLN" ]] && { echo "[FAIL] .shakti not found: $CSOC_APPLN"; exit 1; }

    # 1. Generate csoc.mem
    echo "Generating csoc.mem..."
    elf2hex 16 134217728 "$CSOC_APPLN" 2147483648 > "$BIN_DIR/$CSOC_MEM"
    [[ $? -ne 0 ]] && { echo "[FAIL] elf2hex failed."; exit 1; }

    # 2. Generate isoc.mem
    #echo "Generating isoc.mem..."
    #elf2hex 16 134217728 "$ISOC_APPLN" 2147483648 > "$BIN_DIR/$ISOC_MEM"

    # 3. code.mem is csoc.mem directly — csoc program already occupies the
    #    correct address range in the full 134217728-line address space.
    #    No slicing needed; the full file is the correct code.mem.
    echo "Generating code.mem from csoc.mem..."
    cp "$BIN_DIR/$CSOC_MEM" "$BIN_DIR/$CODE_MEM"

    # Step A: not applicable — no isoc base to prefix
    #sed -n "1,$((START_LINE - 1))p" "$BIN_DIR/$ISOC_MEM" > "$BIN_DIR/$CODE_MEM"

    # Step B: not applicable — full csoc.mem is used, not a slice
    #sed -n "${START_LINE},${END_LINE}p" "$BIN_DIR/$CSOC_MEM" > "$BIN_DIR/$CODE_MEM"

    # Step C: not applicable — no isoc tail to append
    #sed -n "$((END_LINE + 1)),\$p" "$BIN_DIR/$ISOC_MEM" >> "$BIN_DIR/$CODE_MEM"

# ─── isoc_csoc target ─────────────────────────────────────────────────────────
elif [[ "$TARGET" == "isoc_csoc" ]]; then

    # Resolve each soc separately — isoc_appln and csoc_appln may differ
    # (e.g. when run_sim.sh passes suffixed _isoc/_csoc .shakti paths)
    resolve_appln "isoc" "$ISOC_APPLN_OVERRIDE"
    ISOC_APPLN="$RESOLVED_APPLN"

    resolve_appln "csoc" "$CSOC_APPLN_OVERRIDE"
    CSOC_APPLN="$RESOLVED_APPLN"

    echo "[INFO] Target      : isoc_csoc"
    echo "[INFO] isoc .shakti: $ISOC_APPLN"
    echo "[INFO] csoc .shakti: $CSOC_APPLN"
    [[ ! -f "$ISOC_APPLN" ]] && { echo "[FAIL] isoc .shakti not found: $ISOC_APPLN"; exit 1; }
    [[ ! -f "$CSOC_APPLN" ]] && { echo "[FAIL] csoc .shakti not found: $CSOC_APPLN"; exit 1; }

    # 1. Generate csoc.mem
    echo "Generating csoc.mem..."
    elf2hex 16 134217728 "$CSOC_APPLN" 2147483648 > "$BIN_DIR/$CSOC_MEM"
    [[ $? -ne 0 ]] && { echo "[FAIL] elf2hex failed for csoc."; exit 1; }

    # 2. Generate isoc.mem
    echo "Generating isoc.mem..."
    elf2hex 16 134217728 "$ISOC_APPLN" 2147483648 > "$BIN_DIR/$ISOC_MEM"
    [[ $? -ne 0 ]] && { echo "[FAIL] elf2hex failed for isoc."; exit 1; }

    # 3. Splice csoc into isoc → code.mem
    echo "Generating code.mem with replaced line range..."

    # Step A: print lines before START_LINE from isoc.mem
    sed -n "1,$((START_LINE - 1))p" "$BIN_DIR/$ISOC_MEM" > "$BIN_DIR/$CODE_MEM"

    # Step B: insert csoc block at START_LINE:END_LINE
    sed -n "${START_LINE},${END_LINE}p" "$BIN_DIR/$CSOC_MEM" >> "$BIN_DIR/$CODE_MEM"

    # Step C: append the rest of isoc.mem after END_LINE
    sed -n "$((END_LINE + 1)),\$p" "$BIN_DIR/$ISOC_MEM" >> "$BIN_DIR/$CODE_MEM"

fi

echo "code.mem generated successfully!"