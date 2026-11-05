#!/bin/bash
# =============================================================================
# save_sim.sh — TriSoC Simulation Result Saver
# Location  : ~/TriSoC_Sim/trisoc/sim_scripts/save_sim.sh
#
# Saves simulation results into the appropriate target subfolder:
#
#   isoc_sim/<save_name>/
#       sdk_<program>/output/      ← full SDK output (all artifacts)
#       bin/
#
#   csoc_sim/<save_name>/
#       sdk_<program>/output/      ← full SDK output (all artifacts)
#       bin/
#
#   isoc_csoc_sim/<save_name>/
#       sdk_<program>/
#           isoc_output/           ← suffixed isoc artifacts only
#           csoc_output/           ← suffixed csoc artifacts only
#       bin/
#
# Usage:
#   ./save_sim.sh --program <name> [--target <isoc|csoc|isoc_csoc>]
#                 [--name <tag>] [--force] [-h]
# =============================================================================

# ─── Anchor to script location ────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# ─── Paths (wdt_port_bundle copy: resolved to this machine; override with env vars) ───
TRISOC_ROOT="${TRISOC_ROOT:-$HOME/Documents/NSM/trisoc}"
SDK_ROOT="${SDK_ROOT:-$HOME/Documents/NSM/trisoc_sdk}"
BIN_DIR="$TRISOC_ROOT/bin"
RESULTS_DIR="${RESULTS_DIR:-$HOME/Documents/NSM/logs/sim_results}"

# ─── Defaults ─────────────────────────────────────────────────────────────────
PROGRAM=""
TARGET="isoc"
CUSTOM_NAME=""
FORCE=0

# ─── Argument Parser ──────────────────────────────────────────────────────────
while [[ "$#" -gt 0 ]]; do
    case $1 in
        --program) PROGRAM="$2";     shift ;;
        --target)  TARGET="$2";      shift ;;
        --name)    CUSTOM_NAME="$2"; shift ;;
        --force)   FORCE=1 ;;
        -h|--help)
            echo ""
            echo "Usage: $0 --program <name> [--target <isoc|csoc|isoc_csoc>] [--name <tag>] [--force]"
            echo ""
            echo "Options:"
            echo "  --program <name>   Application name (e.g. gpt_pwmall). Required."
            echo "  --target  <tgt>    Build target (isoc|csoc|isoc_csoc). Default: isoc"
            echo "  --name    <tag>    Custom tag: saves to <target>_sim/<program>_<tag>/"
            echo "  --force            Overwrite existing result folder if present"
            echo "  -h, --help         Show this help message"
            echo ""
            exit 0 ;;
        *)
            echo "[FAIL] Unknown argument: $1"
            echo "       Run with -h for usage."
            exit 1 ;;
    esac
    shift
done

# ─── Validate ─────────────────────────────────────────────────────────────────
if [[ -z "$PROGRAM" ]]; then
    echo "[FAIL] --program is required."
    exit 1
fi
if [[ "$TARGET" != "isoc" && "$TARGET" != "csoc" && "$TARGET" != "isoc_csoc" ]]; then
    echo "[FAIL] Invalid target: $TARGET. Must be: isoc, csoc, or isoc_csoc"
    exit 1
fi

# ─── Derive save name ─────────────────────────────────────────────────────────
if [[ -n "$CUSTOM_NAME" ]]; then
    SAVE_NAME="${PROGRAM}_${CUSTOM_NAME}"
else
    SAVE_NAME="$PROGRAM"
fi

TARGET_SIM_DIR="$RESULTS_DIR/${TARGET}_sim"

# ─── Helper: resolve filepath for a given soc ─────────────────────────────────
_resolve_filepath() {
    local soc="$1"
    local fp
    fp=$(cd "$SDK_ROOT/software/examples" && \
        make -n --no-print-directory PROGRAM="$PROGRAM" TARGET="$soc" finish 2>/dev/null \
        | grep "^cd " | head -1 \
        | sed "s|^cd ||; s| &&.*||")
    if [[ -z "$fp" ]]; then
        echo "[FAIL] Could not resolve filepath for PROGRAM=$PROGRAM TARGET=$soc."
        exit 1
    fi
    echo "$fp"
}

# ─── Resolve SDK output paths ─────────────────────────────────────────────────
echo "[INFO] Resolving SDK paths for PROGRAM=$PROGRAM TARGET=$TARGET ..."

if [[ "$TARGET" == "isoc" ]]; then
    ISOC_FILEPATH=$(_resolve_filepath "isoc")
    echo "[INFO] isoc filepath: $ISOC_FILEPATH"

elif [[ "$TARGET" == "csoc" ]]; then
    CSOC_FILEPATH=$(_resolve_filepath "csoc")
    echo "[INFO] csoc filepath: $CSOC_FILEPATH"

elif [[ "$TARGET" == "isoc_csoc" ]]; then
    ISOC_FILEPATH=$(_resolve_filepath "isoc")
    CSOC_FILEPATH=$(_resolve_filepath "csoc")
    echo "[INFO] isoc filepath: $ISOC_FILEPATH"
    echo "[INFO] csoc filepath: $CSOC_FILEPATH"
fi

echo "[INFO] Save location : ${TARGET}_sim/$SAVE_NAME/"

# ─── Define result root ───────────────────────────────────────────────────────
RESULT_ROOT="$TARGET_SIM_DIR/$SAVE_NAME"
RESULT_BIN_DIR="$RESULT_ROOT/bin"

# ─── Guard existing folder ────────────────────────────────────────────────────
if [[ -d "$RESULT_ROOT" ]]; then
    if [[ $FORCE -eq 0 ]]; then
        echo "[FAIL] Result folder already exists: $RESULT_ROOT"
        echo "       Use --force to overwrite."
        exit 1
    else
        echo "[WARN] Overwriting existing result folder: $RESULT_ROOT"
        rm -rf "$RESULT_ROOT"
    fi
fi

mkdir -p "$RESULT_BIN_DIR"

# ─── Copy SDK output(s) ───────────────────────────────────────────────────────
if [[ "$TARGET" == "isoc_csoc" ]]; then
    # isoc_csoc: copy only the suffixed artifacts (_isoc / _csoc) to avoid
    # mixing the two compilations which share the same output directory.
    RESULT_ISOC_SDK="$RESULT_ROOT/sdk_${PROGRAM}/isoc_output"
    RESULT_CSOC_SDK="$RESULT_ROOT/sdk_${PROGRAM}/csoc_output"
    mkdir -p "$RESULT_ISOC_SDK"
    mkdir -p "$RESULT_CSOC_SDK"

    ISOC_SDK_SRC="$SDK_ROOT/software/examples/$ISOC_FILEPATH/output"
    CSOC_SDK_SRC="$SDK_ROOT/software/examples/$CSOC_FILEPATH/output"

    echo "[1/2] Copying isoc SDK output (suffixed artifacts) ..."
    [[ ! -d "$ISOC_SDK_SRC" ]] && { echo "[FAIL] isoc SDK output not found: $ISOC_SDK_SRC"; exit 1; }
    for ext in shakti o dump; do
        f="${ISOC_SDK_SRC}/${PROGRAM}_isoc.${ext}"
        [[ -f "$f" ]] && cp "$f" "$RESULT_ISOC_SDK/" || echo "[WARN] Not found: ${PROGRAM}_isoc.${ext}"
    done

    echo "[1/2] Copying csoc SDK output (suffixed artifacts) ..."
    [[ ! -d "$CSOC_SDK_SRC" ]] && { echo "[FAIL] csoc SDK output not found: $CSOC_SDK_SRC"; exit 1; }
    for ext in shakti o dump; do
        f="${CSOC_SDK_SRC}/${PROGRAM}_csoc.${ext}"
        [[ -f "$f" ]] && cp "$f" "$RESULT_CSOC_SDK/" || echo "[WARN] Not found: ${PROGRAM}_csoc.${ext}"
    done
    echo "[1/2] Done."

else
    # isoc or csoc: copy the full SDK output folder
    RESULT_SDK_DIR="$RESULT_ROOT/sdk_${PROGRAM}/output"
    mkdir -p "$RESULT_SDK_DIR"

    if [[ "$TARGET" == "isoc" ]]; then
        SDK_SRC="$SDK_ROOT/software/examples/$ISOC_FILEPATH/output"
    else
        SDK_SRC="$SDK_ROOT/software/examples/$CSOC_FILEPATH/output"
    fi

    echo "[1/2] Copying SDK output ..."
    [[ ! -d "$SDK_SRC" ]] && { echo "[FAIL] SDK output not found: $SDK_SRC"; exit 1; }
    cp -r "$SDK_SRC"/. "$RESULT_SDK_DIR/"
    echo "[1/2] Done."
fi

# ─── Copy bin artifacts ───────────────────────────────────────────────────────
echo "[2/2] Copying simulation artifacts from $BIN_DIR ..."

BIN_ARTIFACTS=(
    "code.mem"
    "isoc.mem"
    "csoc.mem"
    "irtl.dump"
    "irtl.time"
    "crtl.dump"
    "crtl.time"
    "uart0_log"
    "uart1_log"
    "out"
)

MISSING=()
for artifact in "${BIN_ARTIFACTS[@]}"; do
    if [[ -f "$BIN_DIR/$artifact" ]]; then
        cp "$BIN_DIR/$artifact" "$RESULT_BIN_DIR/"
    else
        MISSING+=("$artifact")
    fi
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
    echo "[WARN] The following artifacts were not found and were skipped:"
    for f in "${MISSING[@]}"; do echo "         - $f"; done
fi
echo "[2/2] Done."

# ─── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "            Simulation Results Saved                "
printf " Program  : %-36s\n" "$PROGRAM"
printf " Target   : %-36s\n" "$TARGET"
printf " Save name: %-36s\n" "$SAVE_NAME"
printf " Saved to : %-36s\n" "${TARGET}_sim/$SAVE_NAME/"
echo ""
echo "To replay without recompiling:"
echo "  cd $RESULT_BIN_DIR && ./out"