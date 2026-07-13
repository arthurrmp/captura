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
#   3. Optional: a Developer ID provisioning profile carrying the
#      SensitiveContentAnalysis entitlement at
#      assets/CapturaDeveloperID.provisionprofile. Without it, that
#      entitlement is stripped and the "blur sensitive captures" analysis
#      silently no-ops (macOS falls back to never flagging).
#
# Usage: scripts/release.sh [--skip-notarize]
set -euo pipefail
cd "$(dirname "$0")/.."

NOTARY_PROFILE="${NOTARY_PROFILE:-captura-notary}"
SKIP_NOTARIZE=false
[[ "${1:-}" == "--skip-notarize" ]] && SKIP_NOTARIZE=true

VERSION="$(sed -n 's/^ *MARKETING_VERSION: *"\([^"]*\)".*/\1/p' project.yml | head -1)"
BUILD_NUM="$(sed -n 's/^ *CURRENT_PROJECT_VERSION: *\([0-9][0-9]*\).*/\1/p' project.yml | head -1)"

# 1. Release build (no DEBUG define: dev/preview hooks compiled out).
scripts/build.sh release
APP="build/cli/Captura.app"

# 2. Developer ID signing with hardened runtime.
IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)"
if [[ -z "$IDENTITY" ]]; then
  echo ""
  echo "ERROR: no 'Developer ID Application' certificate in the keychain."
  echo "Create one at developer.apple.com > Certificates > Developer ID Application,"
  echo "download it, and double-click to install. Then re-run this script."
  exit 1
fi

ENTITLEMENTS="Captura/Captura.entitlements"
PROFILE="assets/CapturaDeveloperID.provisionprofile"
# The SCA entitlement may only be claimed when the embedded profile actually
# authorizes it, otherwise AMFI kills the app at launch. Apple grants it to
# Developer ID (Direct) profiles only after approving the capability for
# direct distribution, so check the profile's contents, not just presence.
if [[ -f "$PROFILE" ]] && security cms -D -i "$PROFILE" 2>/dev/null | grep -q sensitivecontentanalysis; then
  echo "Embedding Developer ID provisioning profile (SensitiveContentAnalysis enabled)..."
  cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
else
  echo ""
  if [[ -f "$PROFILE" ]]; then
    echo "WARNING: $PROFILE does not authorize the SensitiveContentAnalysis"
    echo "entitlement (Apple hasn't cleared it for Developer ID distribution"
    echo "on this account). Stripping it: sensitive-capture blurring will be"
    echo "silently disabled in this build. Once Apple includes the capability"
    echo "in Direct-distribution profiles, regenerate the profile and rebuild."
    # Still embed: harmless without the entitlement claim, and future-proof.
    cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
  else
    echo "WARNING: no Developer ID provisioning profile at $PROFILE."
    echo "Stripping the SensitiveContentAnalysis entitlement: sensitive-capture"
    echo "blurring will be disabled in this build."
  fi
  echo ""
  STRIPPED="build/cli/entitlements-release.plist"
  cp "$ENTITLEMENTS" "$STRIPPED"
  /usr/libexec/PlistBuddy -c "Delete :com.apple.developer.sensitivecontentanalysis.client" "$STRIPPED" 2>/dev/null || true
  ENTITLEMENTS="$STRIPPED"
fi

echo "Signing with: $IDENTITY"
codesign --force --deep --sign "$IDENTITY" \
  --options runtime \
  --timestamp \
  --entitlements "$ENTITLEMENTS" \
  "$APP"
codesign --verify --strict --verbose=2 "$APP"

# 3. Notarize + staple.
ZIP="build/cli/Captura-$VERSION.zip"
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

echo ""
echo "Release $VERSION (build $BUILD_NUM):"
echo "  App: $APP"
echo "  Zip: $ZIP"
