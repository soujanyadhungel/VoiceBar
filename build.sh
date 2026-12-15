#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

echo "Running automated VoiceBarTests..."
swift run VoiceBarTests

echo "Building VoiceBar (release)..."
swift build -c release --product VoiceBar

APP_DIR="/Applications/VoiceBar.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
rm -rf "$APP_DIR/Contents/_CodeSignature"
rm -f "$APP_DIR/Contents/MacOS/VoiceBar"

cp ".build/release/VoiceBar" "$APP_DIR/Contents/MacOS/VoiceBar"
cp "Resources/Info.plist" "$APP_DIR/Contents/Info.plist"

SIGN_IDENTITY="${VOICEBAR_SIGN_IDENTITY:-VoiceBar Local Signing}"
if security find-identity -p codesigning 2>/dev/null | grep -q "$SIGN_IDENTITY"; then
    echo "Signing $APP_DIR with persistent identity '$SIGN_IDENTITY' + Hardened Runtime..."
    codesign --force --deep --options runtime \
      --entitlements "Resources/VoiceBar.entitlements" \
      --sign "$SIGN_IDENTITY" "$APP_DIR"
else
    echo "NOTE: '$SIGN_IDENTITY' certificate not found — using ad-hoc signing (see README.md to preserve Accessibility across rebuilds)."
    codesign --force --deep --sign - "$APP_DIR"
fi

echo "Verifying code signature, designated requirement, and Info.plist..."
codesign --verify --deep --strict --verbose=2 "$APP_DIR"
codesign -d -r- "$APP_DIR" 2>&1
plutil -lint "$APP_DIR/Contents/Info.plist"

if [[ "${1:-}" == "--e2e" ]]; then
    echo "Running live end-to-end self-test suite..."
    "$APP_DIR/Contents/MacOS/VoiceBar" --self-test
fi

echo "Installed and verified $APP_DIR successfully!"
