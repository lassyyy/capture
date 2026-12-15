#!/bin/bash
# Builds Capture.app with the Swift compiler from Xcode or the Command Line Tools.
# No Xcode project needed.
#
#   ./build.sh            build a universal app into build/Capture.app
#   ./build.sh --install  also copy it to /Applications and open it
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Capture.app"
MIN_MACOS="14.0"
SDK="$(xcrun --sdk macosx --show-sdk-path)"

echo "Swift: $(xcrun swiftc --version 2>&1 | head -n 1)"
echo "SDK:   $SDK"

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj

for arch in arm64 x86_64; do
  echo "Compiling ${arch}…"
  xcrun swiftc \
    -O -whole-module-optimization \
    -swift-version 5 \
    -parse-as-library \
    -sdk "$SDK" \
    -target "$arch-apple-macos$MIN_MACOS" \
    -module-name Capture \
    -o "build/obj/Capture-$arch" \
    Sources/*.swift
done

lipo -create build/obj/Capture-arm64 build/obj/Capture-x86_64 -output "$APP/Contents/MacOS/Capture"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Ad-hoc signature: runs on this Mac without a developer account. The camera and
# microphone prompts are tied to this signature, so they reappear after each rebuild.
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --strict "$APP"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  rm -rf /Applications/Capture.app
  cp -R "$APP" /Applications/
  xattr -dr com.apple.quarantine /Applications/Capture.app 2>/dev/null || true
  echo "Installed /Applications/Capture.app"
  open /Applications/Capture.app
fi
