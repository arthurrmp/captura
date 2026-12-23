#!/bin/bash
# Builds a debug Captura and runs every self-test side by side.
# Usage: scripts/test.sh [--no-build]
# The recording tests need the Screen Recording permission.
set -uo pipefail
cd "$(dirname "$0")/.."

if [[ "${1:-}" != "--no-build" ]]; then
  xcodebuild -scheme Captura -configuration Debug -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath build/xc -allowProvisioningUpdates -quiet build 2>&1 | grep -E 'error:' && exit 1
fi
APP="build/xc/Build/Products/Debug/Captura.app/Contents/MacOS/Captura"
LOGS="$(mktemp -d)"

run() { "$APP" "$@" > "$LOGS/$(echo "$*" | tr -d ' -')" 2>&1; echo "$? $*" >> "$LOGS/results"; }
run --test-regressions &
run --test-stitch &
run --test-typography &
run --test-persist &
run --test-persist-io &
run --test-recording pause &
run --test-recording sound &
run --test-recording window &
run --test-recording crash &
wait

grep -hE '^(PASS|FAIL)|Fatal error' "$LOGS"/test* | sort | uniq -c | sort -k2 | sed 's/^ *[0-9]* //'
echo
sort -r "$LOGS/results" | awk '{ code = $1; $1 = ""; print (code == 0 ? "ok    " : "FAILED (exit " code ")") $0; bad += code != 0 } END { exit bad > 0 }'
