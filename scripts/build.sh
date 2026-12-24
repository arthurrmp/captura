#!/bin/bash
# Builds Captura.app with the CommandLineTools toolchain (no Xcode needed).
# Usage: scripts/build.sh [debug|release] [install]
#   install: replace /Applications/Captura.app and relaunch it
set -euo pipefail

cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
SDK="/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk"
TARGET="arm64-apple-macos26.0"
BUILD_DIR="build/cli"
APP="$BUILD_DIR/Captura.app"
# Version comes from project.yml, the single source of truth.
VERSION="$(sed -n 's/^ *MARKETING_VERSION: *"\([^"]*\)".*/\1/p' project.yml | head -1)"
BUILD_NUM="$(sed -n 's/^ *CURRENT_PROJECT_VERSION: *\([0-9][0-9]*\).*/\1/p' project.yml | head -1)"
if [[ -z "$VERSION" || -z "$BUILD_NUM" ]]; then
  echo "Could not parse MARKETING_VERSION/CURRENT_PROJECT_VERSION from project.yml" >&2
  exit 1
fi

# Debug builds carry the dev/preview CLI hooks (#if DEBUG); release must not.
OPT_FLAGS=(-Onone -D DEBUG)
if [[ "$CONFIG" == "release" ]]; then
  OPT_FLAGS=(-O)
fi

mkdir -p "$BUILD_DIR"

echo "Compiling ($CONFIG)..."
xcrun --sdk "$SDK" swiftc \
  "${OPT_FLAGS[@]}" \
  -target "$TARGET" \
  -sdk "$SDK" \
  -parse-as-library \
  -module-name Captura \
  -o "$BUILD_DIR/Captura" \
  Captura/*.swift Captura/*/*.swift

echo "Assembling bundle..."
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD_DIR/Captura" "$APP/Contents/MacOS/Captura"

# Process Info.plist variables.
sed -e "s/\$(EXECUTABLE_NAME)/Captura/g" \
    -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/dev.arthurmachado.Captura/g" \
    -e "s/\$(PRODUCT_NAME)/Captura/g" \
    -e "s/\$(MARKETING_VERSION)/$VERSION/g" \
    -e "s/\$(CURRENT_PROJECT_VERSION)/$BUILD_NUM/g" \
    -e "s/\$(MACOSX_DEPLOYMENT_TARGET)/26.0/g" \
    -e "s/\$(UPDATE_FEED)//g" \
    Captura/Info.plist > "$APP/Contents/Info.plist"

# App icon: build .icns from the asset catalog PNGs.
ICONSET="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
SRC="Captura/Assets.xcassets/AppIcon.appiconset"
cp "$SRC/icon_16.png"   "$ICONSET/icon_16x16.png"
cp "$SRC/icon_32.png"   "$ICONSET/icon_16x16@2x.png"
cp "$SRC/icon_32.png"   "$ICONSET/icon_32x32.png"
cp "$SRC/icon_64.png"   "$ICONSET/icon_32x32@2x.png"
cp "$SRC/icon_128.png"  "$ICONSET/icon_128x128.png"
cp "$SRC/icon_256.png"  "$ICONSET/icon_128x128@2x.png"
cp "$SRC/icon_256.png"  "$ICONSET/icon_256x256.png"
cp "$SRC/icon_512.png"  "$ICONSET/icon_256x256@2x.png"
cp "$SRC/icon_512.png"  "$ICONSET/icon_512x512.png"
cp "$SRC/icon_1024.png" "$ICONSET/icon_512x512@2x.png"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist" 2>/dev/null || true

# Sign with the SAME Apple Development identity as the Xcode build so every
# build shares one TCC identity, mixed identities create conflicting Screen
# Recording entries that never resolve.
IDENTITY="-"
for NAME in "Captura Dev Signing" "Apple Development"; do
  if security find-identity -v -p codesigning | grep -q "$NAME"; then IDENTITY="$NAME"; fi
done
echo "Signing ($IDENTITY)..."
codesign --force --sign "$IDENTITY" --entitlements Captura/Captura.entitlements "$APP"

echo "Built $APP"

if [[ "${2:-}" == "install" ]]; then
  echo "Installing to /Applications..."
  # Quits it like a person would: open editors and recordings are saved first.
  swift -e 'import AppKit
    let open = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.arthurmachado.Captura").filter { $0.bundleURL?.path == "/Applications/Captura.app" }
    open.forEach { $0.terminate() }
    for _ in 0..<200 where open.contains(where: { kill($0.processIdentifier, 0) == 0 }) { usleep(100_000) }' 2>/dev/null
  pgrep -f "^/Applications/Captura.app/" >/dev/null && { echo "Captura is still open, nothing was installed"; exit 1; }
  rm -rf /Applications/Captura.app
  ditto "$APP" /Applications/Captura.app
  open /Applications/Captura.app
  echo "Relaunched from /Applications/Captura.app"
fi
