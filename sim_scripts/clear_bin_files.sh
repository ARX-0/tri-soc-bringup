#!/bin/bash

# Define the target binary directory
# Add at the top of clear_bin_files.sh (after #!/bin/bash):
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# ─── Paths (wdt_port_bundle copy: resolved to this machine; override with env vars) ───
TRISOC_ROOT="${TRISOC_ROOT:-$HOME/Documents/NSM/trisoc}"
SDK_ROOT="${SDK_ROOT:-$HOME/Documents/NSM/trisoc_sdk}"
BIN_DIR="$TRISOC_ROOT/bin"
RESULTS_DIR="${RESULTS_DIR:-$HOME/Documents/NSM/logs/sim_results}"

echo "=> Purging simulation artifacts from ${BIN_DIR}/..."

# 1. Core memory files
rm -f "${BIN_DIR}/code.mem"
rm -f "${BIN_DIR}/isoc.mem"
#rm -f "${BIN_DIR}/csoc.mem"

# 2. ISOC RTL simulation logs
rm -f "${BIN_DIR}/irtl.dump"
rm -f "${BIN_DIR}/irtl.time"

# 3. CSOC RTL simulation logs
#rm -f "${BIN_DIR}/crtl.dump"
#rm -f "${BIN_DIR}/crtl.time"

# 4. UART outputs, stats, and signatures
rm -f "${BIN_DIR}/uart0_log"
rm -f "${BIN_DIR}/uart1_log"
rm -f "${BIN_DIR}/rtl.stats"
rm -f "${BIN_DIR}/signature"

echo "[SUCCESS] Simulation environment cleaned."