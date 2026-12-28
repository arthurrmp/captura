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

run() {
  local log="$LOGS/$(echo "$*" | tr -cd 'a-zA-Z' | cut -c1-20)$RANDOM"
  # The checks compare English texts, also on a Mac in another language.
  "$APP" -AppleLanguages '(en)' "$@" > "$log" 2>&1 & local app=$!
  # A part that is stuck says where, and does not hold up the others.
  ( for _ in $(seq 240); do sleep 1; kill -0 $app 2>/dev/null || exit; done
    sample $app 1 -file "$log.stuck" > /dev/null 2>&1; kill -9 $app ) &
  wait $app; local code=$?
  [[ -f "$log.stuck" ]] && echo "stuck, see $log.stuck"
  grep -qE '^FAIL' "$log" && code=1
  echo "$code $(echo "$*" | sed "s#$LOGS/##g; s/ -saveDirectory.*//")" >> "$LOGS/results"
}
for part in $("$APP" --test-regressions parts 2>/dev/null | tail -1); do run --test-regressions "$part" & done
run --test-stitch &
run --test-typography &
run --test-persist &
run --test-persist-io &
run --test-recording pause &
run --test-recording sound &
run --test-recording window &
run --test-recording crash &
run --test-recording look &
run --test-recording privacy &
run --test-recording zoom &
run --test-recording edit &
run --test-recording pieces &
run --test-recording cuts &
run --test-recording ahead &
run --test-recording time &
run --test-recording person &
run --preview-gallery "$LOGS/record-use" --only record-use &
run --preview-gallery "$LOGS/zoom" --only zoom &
run --preview-gallery "$LOGS/video-edit" --only video-edit &
run --preview-gallery "$LOGS/video-time" --only video-time &
run --preview-gallery "$LOGS/video-person" --only video-person &
run --preview-gallery "$LOGS/lights" --only lights &
run --preview-gallery "$LOGS/scroll" --only scroll &
run --preview-gallery "$LOGS/card-use" --only card-use &
run --preview-gallery "$LOGS/choose" --only aim,modes &
run --preview-gallery "$LOGS/scrolling" --only scrolling &
run --preview-gallery "$LOGS/pinned" --only pinned &
run --preview-gallery "$LOGS/keys" --only keys &
run --preview-gallery "$LOGS/recents" --only recents &
run --preview-gallery "$LOGS/search" --only search &
run --preview-gallery "$LOGS/text" --only text &
run --preview-gallery "$LOGS/open" --only open &
run --preview-gallery "$LOGS/shortcuts" --only shortcuts &
run --preview-gallery "$LOGS/quit" --only quit &
run --preview-gallery "$LOGS/stuck" --only quit-stuck &
run --preview-gallery "$LOGS/quit-video" --only quit-video &
mkdir -p "$LOGS/captura-card-test"
# These settings are for this run only, nothing is stored.
run --preview-gallery "$LOGS/card-real" --only card-real -saveDirectory "file://$LOGS/captura-card-test/" \
  -copyToClipboardAfterCapture '<false/>' -autoSaveToFolder '<true/>' -openEditorAfterCapture '<false/>' &
wait

scripts/texts.py > "$LOGS/texts"; echo "$? texts in every language" >> "$LOGS/results"; grep -v '^All texts' "$LOGS/texts"
grep -hE '^(PASS|FAIL)|Fatal error' "$LOGS"/test* "$LOGS"/preview* | sort | uniq -c | sort -k2 | sed 's/^ *[0-9]* //'
echo
sort -r "$LOGS/results" | awk '{ code = $1; $1 = ""; print (code == 0 ? "ok    " : "FAILED (exit " code ")") $0; bad += code != 0 } END { exit bad > 0 }'
