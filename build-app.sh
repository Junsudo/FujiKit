#!/bin/bash
# Build the FujiWireless and FujiUSB app bundles from source, from scratch.
# This is the shipped product — everything the repo needs to produce it
# lives here, so a fresh clone can build the app, not just the CLI.
#
#   ./build-app.sh              build + assemble into ./dist
#   ./build-app.sh --install    also copy to ~/Applications, without launching:
#                               FujiWireless raises a network when it starts
set -euo pipefail
cd "$(dirname "$0")"

BIN_NAME="FujiWirelessMac"

echo "Building release binary…"
swift build -c release --product "$BIN_NAME"
BIN=$(swift build -c release --product "$BIN_NAME" --show-bin-path)/"$BIN_NAME"
[ -f "$BIN" ] || { echo "build produced no binary at $BIN"; exit 1; }

# One binary, two bundles: the Info.plist's FujiLink key decides the link.
assemble() {
  local APP_NAME=$1 PLIST=$2 ICON=$3
  local BUNDLE="dist/${APP_NAME}.app"
  echo "Assembling ${BUNDLE}…"
  [ -d "$BUNDLE" ] && chmod -R u+w "$BUNDLE"
  rm -rf "$BUNDLE"
  mkdir -p "${BUNDLE}/Contents/MacOS" "${BUNDLE}/Contents/Resources" "${BUNDLE}/Contents/Frameworks"
  cp "App/${ICON}.icns" "${BUNDLE}/Contents/Resources/${ICON}.icns"
  cp "App/${PLIST}" "${BUNDLE}/Contents/Info.plist"
  cp "$BIN" "${BUNDLE}/Contents/MacOS/${APP_NAME}"
  chmod +x "${BUNDLE}/Contents/MacOS/${APP_NAME}"
  # FUJIFILM Camera Control SDK runtime, loaded from Contents/Frameworks/XSDK.
  cp -R Vendor/FujiXSDK/macOS "${BUNDLE}/Contents/Frameworks/XSDK"
  # The SDK reads its model table from the main bundle's Resources. Without it
  # every camera falls back to FF0000, which knows only 51 of the 700-odd APIs.
  cp Vendor/FujiXSDK/macOS/XSDK.DAT "${BUNDLE}/Contents/Resources/XSDK.DAT"
  # A real GFX100RF picture for the demo (FUJI_TETHER_DEMO=1): no camera needed.
  cp App/Demo/demo-liveview.jpg "${BUNDLE}/Contents/Resources/demo-liveview.jpg"
  # The SDK ships read-only; the next build's rm -rf must be able to replace it.
  chmod -R u+w "${BUNDLE}/Contents/Frameworks/XSDK"
  codesign --force --deep --sign - "${BUNDLE}"
}

assemble FujiWireless Info.plist AppIcon
assemble FujiUSB Info-USB.plist AppIconUSB
# The demo: the USB app's window with made-up settings and a real picture, no camera.
assemble FujiDemo Info-Demo.plist AppIconUSB
echo "Done → dist/FujiWireless.app, dist/FujiUSB.app, dist/FujiDemo.app"

if [ "${1:-}" = "--install" ]; then
  for APP_NAME in FujiWireless FujiUSB FujiDemo; do
    DEST="${HOME}/Applications/${APP_NAME}.app"
    # One instance only: a stale copy would hold the old session.
    if pgrep -xq "${APP_NAME}"; then
      echo "quitting running ${APP_NAME}…"
      osascript -e "tell application \"${APP_NAME}\" to quit" >/dev/null 2>&1 || true
      for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -xq "${APP_NAME}" || break; sleep 0.5; done
      pgrep -xq "${APP_NAME}" && pkill -x "${APP_NAME}" && sleep 0.5
    fi
    rm -rf "$DEST"
    cp -R "dist/${APP_NAME}.app" "$DEST"
    echo "installed → ${DEST}"
  done
fi
