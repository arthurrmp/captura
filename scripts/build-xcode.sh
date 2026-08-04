#!/bin/bash
# Builds Captura with Xcode (Apple Development signing + provisioning), which
# enables restricted entitlements like SensitiveContentAnalysis.
# Requires: Xcode license accepted, Apple ID added in Xcode > Settings > Accounts.
# Usage: scripts/build-xcode.sh [install]
set -euo pipefail
cd "$(dirname "$0")/.."

# Point DEVELOPER_DIR at a different Xcode (e.g. a beta) to override.
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

echo "Building with $(xcodebuild -version | head -1)..."
xcodebuild -scheme Captura -configuration Release \
  -derivedDataPath build/xc \
  -allowProvisioningUpdates \
  -allowProvisioningDeviceRegistration \
  build | tail -3

APP="build/xc/Build/Products/Release/Captura.app"
echo "Built $APP"
codesign -dv "$APP" 2>&1 | grep -E "Authority|TeamIdentifier" | head -3 || true

if [[ "${1:-}" == "install" ]]; then
  echo "Installing to /Applications..."
  pkill -x Captura 2>/dev/null || true
  sleep 0.5
  rm -rf /Applications/Captura.app
  ditto "$APP" /Applications/Captura.app
  open /Applications/Captura.app
  echo "Relaunched from /Applications/Captura.app"
fi
