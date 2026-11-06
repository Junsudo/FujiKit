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
[ -d "$BUNDLE" ] && chmod -R u+w "$BUNDLE"
rm -rf "$BUNDLE"
mkdir -p "${BUNDLE}/Contents/MacOS" "${BUNDLE}/Contents/Resources"
cp App/AppIcon.icns "${BUNDLE}/Contents/Resources/AppIcon.icns"
cp App/Info.plist "${BUNDLE}/Contents/Info.plist"
cp "$BIN" "${BUNDLE}/Contents/MacOS/${APP_NAME}"
chmod +x "${BUNDLE}/Contents/MacOS/${APP_NAME}"
# FUJIFILM Camera Control SDK runtime (wireless/USB tether). The SDK's own
# redistributable set, loaded at run time from Contents/Frameworks/XSDK.
mkdir -p "${BUNDLE}/Contents/Frameworks"
cp -R Vendor/FujiXSDK/macOS "${BUNDLE}/Contents/Frameworks/XSDK"
# The SDK reads its model table from the main bundle's Resources. Without it
# every camera falls back to FF0000, which knows only 51 of the 700-odd APIs.
cp Vendor/FujiXSDK/macOS/XSDK.DAT "${BUNDLE}/Contents/Resources/XSDK.DAT"
# The SDK ships its files read-only; make the copy writable so the next
# build's rm -rf and the re-sign below can replace it.
chmod -R u+w "${BUNDLE}/Contents/Frameworks/XSDK"

echo "3/4  Ad-hoc code-signing…"
codesign --force --deep --sign - "${BUNDLE}"

echo "4/4  Done → ${BUNDLE}"
if [ "${1:-}" = "--install" ]; then
  DEST="${HOME}/Applications/${APP_NAME}.app"
  # One instance only: quit whatever copy is running before the new one
  # launches, or every rebuild stacks another app holding the old session.
  if pgrep -xq "${APP_NAME}"; then
    echo "quitting running ${APP_NAME}…"
    osascript -e "tell application \"${APP_NAME}\" to quit" >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -xq "${APP_NAME}" || break; sleep 0.5; done
    pgrep -xq "${APP_NAME}" && pkill -x "${APP_NAME}" && sleep 0.5
  fi
  rm -rf "$DEST"
  cp -R "$BUNDLE" "$DEST"
  echo "installed → ${DEST}"
  open "$DEST"
fi
