#!/usr/bin/env bash
# verify_ios_fast.sh — Token-minimal, hard-fail iOS + G2 simulator verification gate.
#
# Suppresses noisy [brain] runtime logs on pass (printing ONLY failures + concise summary)
# and enforces hard exit(1) on:
#   1. Hostile-SDK & negative-control failure modes (`test_enterprise_failure_modes.swift`)
#   2. Golden hub-plugin contract + real `evenhub-simulator` optical parity (`diffPx <= 64`)
#      + BLE single-rebuild / zero-!LAG timing budgets (`verify_enterprise_golden_and_sim.py`)

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_DIR"

export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
export NO_PROXY="127.0.0.1,localhost"
export no_proxy="127.0.0.1,localhost"

LOG_DIR="/tmp/joat_ios_fast_gate"
mkdir -p "$LOG_DIR"

PY="/Users/joatakinwale/Developer/joatGlass/.venv/bin/python3"
[ -x ".venv/bin/python3" ] && PY=".venv/bin/python3"

echo "[gate 0/2] Checking AppIntents metadata against ITMS-90626..."
python3 scripts/check_appintents_itms.py apps/ios-companion/Sources/Intents.swift

if ! xcrun simctl list devices booted 2>/dev/null | grep -q "(Booted)"; then
  BOOT_UDID="$(xcrun simctl list devices available 2>/dev/null | grep -E "iPhone.* \([0-9A-F-]{36}\)" | head -n 1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')"
  if [ -n "${BOOT_UDID:-}" ]; then
    echo "[gate] Booting iOS Simulator $BOOT_UDID..."
    xcrun simctl boot "$BOOT_UDID" >/dev/null 2>&1 || true
    xcrun simctl bootstatus "$BOOT_UDID" -b >/dev/null 2>&1
  fi
fi

echo "[gate 1/2] Running adversarial & negative-control failure suite..."
if ! xcrun swift tests/ios/test_enterprise_failure_modes.swift >"$LOG_DIR/failure_modes.log" 2>&1; then
  echo "FAIL: test_enterprise_failure_modes.swift (tail):" >&2
  grep -E "FAIL:|error:|RESULT:" "$LOG_DIR/failure_modes.log" | tail -n 35 >&2 || tail -n 35 "$LOG_DIR/failure_modes.log" >&2
  exit 1
fi
grep "FAILURE-MODE SUITE RESULT:" "$LOG_DIR/failure_modes.log"

echo "[gate 2/2] Running golden + evenhub-simulator optical & BLE timing hard gate..."
if ! "$PY" tests/ios/verify_enterprise_golden_and_sim.py --out-dir /tmp/joat_enterprise_seam_verify >"$LOG_DIR/golden_sim.log" 2>&1; then
  echo "FAIL: verify_enterprise_golden_and_sim.py (failures):" >&2
  tail -n 60 "$LOG_DIR/golden_sim.log" >&2
  exit 1
fi
grep -E "OPTICAL SIMULATOR AUDIT:|ALL GOLDEN|\!LAG|\!2xREB|\!>3s" "$LOG_DIR/golden_sim.log" || true
echo "[gate] PASS — full logs & 80 simulator PNGs in /tmp/joat_enterprise_seam_verify"
