#!/bin/bash

# Build macFrame.app from the Swift sources in src/.

set -e

cd "$(dirname "$0")"

APP_DIR="build/macFrame.app"

echo "Building macFrame..."

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp resources/Info.plist "$APP_DIR/Contents/Info.plist"
cp resources/AppIcon.icns "$APP_DIR/Contents/Resources/AppIcon.icns"

swiftc -o "$APP_DIR/Contents/MacOS/macFrame" \
    src/MacFrame.swift \
    src/SwiftBorders.swift \
    -framework AppKit \
    -framework ApplicationServices \
    -framework QuartzCore \
    -framework CoreImage \
    -framework ScreenCaptureKit \
    -O


# Sign with a stable identity so TCC grants (Accessibility / Screen
# Recording) survive rebuilds; fall back to ad-hoc signing.
SIGN_IDENTITY="${MACFRAME_SIGN_IDENTITY:-MacFrame Dev}"
if security find-identity -p codesigning 2>/dev/null | grep -q "\"${SIGN_IDENTITY}\""; then
    codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
else
    codesign --force --deep --sign - "$APP_DIR"
fi

echo "Build complete: $APP_DIR"
echo "Run with: open $APP_DIR"
