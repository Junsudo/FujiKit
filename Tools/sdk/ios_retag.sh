#!/bin/zsh
# The macOS SDK binaries, retagged so iOS will load them. They link nothing
# macOS-only (CoreFoundation, Foundation, ImageCaptureCore, libc++, libobjc).
#   Tools/sdk/ios_retag.sh <out-dir> [iossim|ios]
# Tried 2026-11-10 in the iOS 27 simulator: all four load, XSDK_Init returns 0,
# Detect returns 0 with no camera, the model's code table answers. Not yet on a phone.
set -e
OUT=${1:?out dir}; PLATFORM=${2:-iossim}
SRC=${0:A:h:h:h}/Vendor/FujiXSDK/macOS
mkdir -p "$OUT"
cp -R "$SRC"/XAPI.bundle "$SRC"/FF0021API.bundle "$SRC"/FF0000API.bundle "$OUT"/
cp "$SRC"/FTLPTP.dylib "$SRC"/FTLPTPIP.dylib "$SRC"/XSDK.DAT "$OUT"/
F=/System/Library/Frameworks
for f in XAPI.bundle/Contents/MacOS/XAPI FF0021API.bundle/Contents/MacOS/FF0021API FF0000API.bundle/Contents/MacOS/FF0000API FTLPTP.dylib FTLPTPIP.dylib; do
  lipo -thin arm64 "$OUT/$f" -o "$OUT/$f.a"
  xcrun vtool -set-build-version $PLATFORM 15.0 27.0 -replace -output "$OUT/$f" "$OUT/$f.a" 2>/dev/null
  rm "$OUT/$f.a"
  install_name_tool \
    -change $F/CoreFoundation.framework/Versions/A/CoreFoundation $F/CoreFoundation.framework/CoreFoundation \
    -change $F/Foundation.framework/Versions/C/Foundation $F/Foundation.framework/Foundation \
    -change $F/ImageCaptureCore.framework/Versions/A/ImageCaptureCore $F/ImageCaptureCore.framework/ImageCaptureCore \
    "$OUT/$f" 2>/dev/null
  codesign -f -s - "$OUT/$f" 2>/dev/null
done
# iOS CFBundle reads only the flat layout: in a Contents/MacOS bundle it finds no
# executable, and XAPI (which reaches the model through CFBundle) answers
# NO_MODEL_MODULE for every SetProp. XAPI itself stays deep: it finds the model
# modules at ../../../ from its own executable.
for m in FF0021API FF0000API; do
  mv "$OUT/$m.bundle/Contents/MacOS/$m" "$OUT/$m.bundle/$m"
  mv "$OUT/$m.bundle/Contents/Info.plist" "$OUT/$m.bundle/Info.plist"
  rm -rf "$OUT/$m.bundle/Contents"
done
echo "retagged for $PLATFORM in $OUT"
