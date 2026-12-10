#!/bin/bash
# Build ProxyBridge.app from source.
#   ./scripts/build-app.sh              -> build/ProxyBridge.app
#   ./scripts/build-app.sh --install    -> also copy to /Applications and launch
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="ProxyBridge"
BUNDLE="build/${APP_NAME}.app"

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$BUNDLE/Contents/MacOS/$APP_NAME"
cp Info.plist "$BUNDLE/Contents/Info.plist"
[ -f icon/AppIcon.icns ] && cp icon/AppIcon.icns "$BUNDLE/Contents/Resources/"
cp icon/MenuBarIcon*.png "$BUNDLE/Contents/Resources/" 2>/dev/null || true

codesign --force --deep --sign - "$BUNDLE"
echo "built: $(pwd)/$BUNDLE"

if [ "${1:-}" = "--install" ]; then
  osascript -e 'tell application id "com.proxybridge.app" to quit' 2>/dev/null || true
  sleep 1
  rm -rf "/Applications/${APP_NAME}.app"
  cp -R "$BUNDLE" "/Applications/${APP_NAME}.app"
  codesign --force --deep --sign - "/Applications/${APP_NAME}.app"
  open -a "/Applications/${APP_NAME}.app"
  echo "installed: /Applications/${APP_NAME}.app"
fi
