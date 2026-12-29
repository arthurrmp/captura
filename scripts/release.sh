#!/bin/bash
# Builds, signs, notarizes, and staples a distributable Captura.app.
#
# Requirements (one-time setup):
#   1. A "Developer ID Application" certificate installed in the keychain
#      (create at developer.apple.com > Certificates, download, double-click).
#   2. Notarization credentials stored once via:
#        xcrun notarytool store-credentials captura-notary \
#          --apple-id <apple-id-email> --team-id 7YSH7252WC
#      (generate an app-specific password at appleid.apple.com)
#   3. The update signing key, in the login keychain (account "captura"). Its
#      public half is SUPublicEDKey in Info.plist. Without this exact key,
#      installed copies refuse every update. Back it up once with:
#        build/xc/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys \
#          --account captura -x <file>
#
# What is new goes into build/notes-<version>.md first. The part above
# "## You need" is also shown in the app, before somebody updates.
#
# The result is build/release. Put BOTH the zip and appcast.xml into the GitHub
# release v<version>, and make it the latest one: without appcast.xml there,
# installed copies find no updates.
#
# Usage: scripts/release.sh [--skip-notarize]
set -euo pipefail
cd "$(dirname "$0")/.."

NOTARY_PROFILE="${NOTARY_PROFILE:-captura-notary}"
SKIP_NOTARIZE=false
[[ "${1:-}" == "--skip-notarize" ]] && SKIP_NOTARIZE=true

VERSION="$(sed -n 's/^ *MARKETING_VERSION: *"\([^"]*\)".*/\1/p' project.yml | head -1)"
BUILD_NUM="$(sed -n 's/^ *CURRENT_PROJECT_VERSION: *\([0-9][0-9]*\).*/\1/p' project.yml | head -1)"

NOTES="build/notes-$VERSION.md"
if [[ ! -f "$NOTES" ]]; then
  echo "ERROR: write $NOTES first: what is new in this version."
  exit 1
fi

# 1. Release build (no DEBUG define: dev/preview hooks compiled out).
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
OUT="build/release"
WORK="build/release-work"
rm -rf "$WORK"
mkdir -p "$OUT" "$WORK"
xcodebuild -scheme Captura -configuration Release -derivedDataPath build/xc \
  -allowProvisioningUpdates -quiet ${UPDATE_FEED:+UPDATE_FEED="$UPDATE_FEED"} build
APP="$WORK/Captura.app"
ditto build/xc/Build/Products/Release/Captura.app "$APP"
# With the old date the Dock would keep showing the old icon.
touch "$APP"
rm -f "$APP/Contents/embedded.provisionprofile"
FEED="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist")"

# 2. Developer ID signing with hardened runtime.
IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)"
if [[ -z "$IDENTITY" ]]; then
  echo ""
  echo "ERROR: no 'Developer ID Application' certificate in the keychain."
  echo "Create one at developer.apple.com > Certificates > Developer ID Application,"
  echo "download it, and double-click to install. Then re-run this script."
  exit 1
fi

echo "Signing with: $IDENTITY"
# Sparkle's helpers first, from the inside out, each with its own entitlements.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
sign() { codesign --force --sign "$IDENTITY" --options runtime --timestamp "$@"; }
sign "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
sign "$SPARKLE/Versions/B/Autoupdate"
sign "$SPARKLE/Versions/B/Updater.app"
sign "$SPARKLE"
codesign --force --sign "$IDENTITY" \
  --options runtime \
  --timestamp \
  --entitlements Captura/Captura.entitlements \
  "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

# 3. Notarize + staple.
ZIP="$OUT/Captura-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

if $SKIP_NOTARIZE; then
  echo "Skipping notarization (--skip-notarize)."
else
  echo "Submitting to Apple notary service (profile: $NOTARY_PROFILE)..."
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  # Re-zip with the stapled ticket inside.
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  echo "Gatekeeper check:"
  spctl --assess --type execute --verbose=2 "$APP" || true
fi

# 4. The signed list of versions, with only this one in it: the files of a
# release have their own address on GitHub, with the version in it.
if [[ -n "$FEED" ]]; then
  LIST="$WORK/list"
  mkdir -p "$LIST"
  cp "$ZIP" "$LIST/"
  sed '/^## You need/,$d' "$NOTES" > "$LIST/Captura-$VERSION.md"
  build/xc/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast \
    --account captura --embed-release-notes --maximum-deltas 0 \
    --download-url-prefix "${FEED%/latest/download/*}/download/v$VERSION/" "$LIST"
  mv "$LIST/appcast.xml" "$OUT/appcast.xml"
else
  echo "No UPDATE_FEED in project.yml: this build cannot update itself."
fi

echo ""
echo "Release $VERSION (build $BUILD_NUM):"
echo "  App: $APP"
echo "  Zip: $ZIP"
[[ -z "$FEED" ]] || echo "  List: $OUT/appcast.xml"
