#!/bin/bash
# Fail the combined run if any suite fails. Run both simulators even when
# XCTest or an independent Bluetooth fault scenario reports a failure.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export NO_PROXY=127.0.0.1,localhost no_proxy=127.0.0.1,localhost
LOG_DIR=$(mktemp -d /private/tmp/joat-paired.XXXXXX)
echo "Verification logs and simulated screens in $LOG_DIR"
PY=python3
[ -x .venv/bin/python3 ] && PY=.venv/bin/python3

# All stages must use the same iPhone. Do not pick an arbitrary booted iPad.
selected=$(xcrun simctl list devices available -j | "$PY" -c '
import json, os, re, sys
wanted = os.environ.get("JOAT_SIMULATOR_UDID")
phones = [d for runtime, devices in json.load(sys.stdin)["devices"].items()
          if re.search(r"\.iOS-(?:2[6-9]|[3-9]\d)-", runtime)
          for d in devices if d.get("deviceTypeIdentifier", "").split(".")[-1].startswith("iPhone")
          and (not wanted or d["udid"] == wanted)]
if not phones:
    sys.exit("No eligible iPhone simulator (iOS 26+) for this run")
print(max(phones, key=lambda d: d["state"] == "Booted")["udid"])
')
export JOAT_SIMULATOR_UDID="$selected"
xcrun simctl bootstatus "$selected" -b
echo "Using iPhone simulator $selected"
status=0
run_suite() {
    local name="$1" log="$LOG_DIR/$1.log"
    shift
    echo "Running $name"
    if "$@" >"$log" 2>&1; then
        grep -E 'TEST SUCCEEDED|Executed [0-9]+ tests|SUITE RESULT:|PAGE TRAFFIC CHECK PASSED|PAIRED DISPLAY PASSED|ITMS-90626 OK' "$log" | tail -n 3 || true
    else
        echo "FAILED $name ($log)" >&2
        grep -E 'FAIL:|error:|RESULT:|Error:|TEST FAILED' "$log" | tail -n 25 >&2 || tail -n 12 "$log" >&2
        status=1
    fi
}
run_suite metadata "$PY" scripts/check_appintents_itms.py apps/ios-companion/Sources/Intents.swift
run_suite paired "$PY" tests/ios/verify_paired_display.py --out-dir "$LOG_DIR"
run_suite native bash tests/ios/test_native_scheme.sh
run_suite failure_modes xcrun swift tests/ios/test_enterprise_failure_modes.swift
exit "$status"
