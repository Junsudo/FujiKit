#!/bin/bash
# Build the FujiWireless.app macOS bundle from source, from scratch.
# This is the shipped product — everything the repo needs to produce it
# lives here, so a fresh clone can build the app, not just the CLI.
#
#   ./build-app.sh              build + assemble into ./dist/FujiWireless.app
#   ./build-app.sh --install    also copy to ~/Applications and launch
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="FujiWireless"
BUNDLE="dist/${APP_NAME}.app"
EXEC="Sources built product"

echo "1/4  Building release binary…"
swift build -c release --product FujiWirelessMac

BIN=$(swift build -c release --product FujiWirelessMac --show-bin-path)/FujiWirelessMac
[ -f "$BIN" ] || { echo "build produced no binary at $BIN"; exit 1; }

echo "2/4  Assembling ${BUNDLE}…"
rm -rf "$BUNDLE"
mkdir -p "${BUNDLE}/Contents/MacOS" "${BUNDLE}/Contents/Resources"
cp App/Info.plist "${BUNDLE}/Contents/Info.plist"
cp "$BIN" "${BUNDLE}/Contents/MacOS/${APP_NAME}"
chmod +x "${BUNDLE}/Contents/MacOS/${APP_NAME}"

echo "3/4  Ad-hoc code-signing (Bluetooth/Wi-Fi/Location entitlements need a signed bundle)…"
codesign --force --deep --sign - "${BUNDLE}"

echo "4/4  Done → ${BUNDLE}"
if [ "${1:-}" = "--install" ]; then
  DEST="${HOME}/Applications/${APP_NAME}.app"
  rm -rf "$DEST"
  cp -R "$BUNDLE" "$DEST"
  echo "installed → ${DEST}"
  open "$DEST"
fi
