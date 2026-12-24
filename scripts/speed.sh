#!/bin/bash
# How fast Captura feels and how much memory it takes (see SpeedTests.swift).
# Builds an optimized copy that still has the test hooks, without Xcode's
# build system, and signs it like the real one, so that it may see the screen.
# Usage: scripts/speed.sh [build|name,name...]   (no name: everything)
# Put another copy first to compare with it: BASE=/path/Captura.app scripts/speed.sh menu
set -euo pipefail
cd "$(dirname "$0")/.."

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
OUT="build/speed"
APP="$OUT/Captura.app"
# Icons and the Info.plist come from a finished app.
FROM="${FROM:-/Applications/Captura.app}/Contents"

if [[ "${1:-}" != "--no-build" ]]; then
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  xcrun swiftc -O -whole-module-optimization -num-threads 10 -D DEBUG -parse-as-library -module-name Captura -swift-version 5 \
    -target arm64-apple-macos26.0 -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
    -plugin-path "$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins" \
    -o "$OUT/Captura.new" Captura/*.swift Captura/*/*.swift 2>&1 | grep -E ' error: ' && exit 1
  mv "$OUT/Captura.new" "$APP/Contents/MacOS/Captura"
  cp "$FROM/Info.plist" "$APP/Contents/Info.plist"
  cp "$FROM/Resources/"* "$APP/Contents/Resources/" 2>/dev/null || true
  # Lets tools like heap, leaks and vmmap look inside.
  cp Captura/Captura.entitlements "$OUT/speed.entitlements"
  /usr/libexec/PlistBuddy -c 'Add :com.apple.security.get-task-allow bool true' "$OUT/speed.entitlements"
  codesign --force --options runtime -s "Apple Development" --entitlements "$OUT/speed.entitlements" "$APP" 2>/dev/null
else
  shift
fi
[[ "${1:-}" == "build" ]] && { echo "built $APP"; exit 0; }

show() { "$1/Contents/MacOS/Captura" --test-speed ${2:+"$2"} 2>/dev/null | sed 's/^speed: //'; }
if [[ -n "${BASE:-}" ]]; then
  # Before and after, side by side.
  show "$BASE" "${1:-}" > "$OUT/before.txt"
  show "$APP" "${1:-}" > "$OUT/after.txt"
  awk -F' [|] ' 'NR == FNR { old[$1 "|" $2] = $3; next } { printf "%-40s %-42s %12s -> %s\n", $1, $2, old[$1 "|" $2], $3 }' "$OUT/before.txt" "$OUT/after.txt"
else
  show "$APP" "${1:-}"
fi
