#!/bin/bash
# Builds Captura with Xcode (Apple Development signing).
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
  # Quits it like a person would: open editors and recordings are saved first.
  swift -e 'import AppKit
    let open = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.arthurmachado.Captura").filter { $0.bundleURL?.path == "/Applications/Captura.app" }
    open.forEach { $0.terminate() }
    for _ in 0..<200 where open.contains(where: { kill($0.processIdentifier, 0) == 0 }) { usleep(100_000) }' 2>/dev/null
  pgrep -f "^/Applications/Captura.app/" >/dev/null && { echo "Captura is still open, nothing was installed"; exit 1; }
  rm -rf /Applications/Captura.app
  ditto "$APP" /Applications/Captura.app
  # With the old date the Dock would keep showing the old icon.
  touch /Applications/Captura.app
  open /Applications/Captura.app
  echo "Relaunched from /Applications/Captura.app"
fi
