#!/bin/zsh
# Compila PS5View.app (solo necesita las Command Line Tools de Xcode).
set -e
cd "$(dirname "$0")"
APP=build/PS5View.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -target arm64-apple-macos15.0 \
  Sources/*.swift -o "$APP/Contents/MacOS/PS5View" \
  -framework AppKit -framework AVFoundation -framework Metal -framework MetalFX \
  -framework QuartzCore -framework CoreAudio -framework IOKit
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Listo: $APP"
