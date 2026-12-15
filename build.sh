#!/bin/zsh
# Builds build/Glide.app. Usage: ./build.sh [--install]   (--install copies it to ~/Applications)
set -euo pipefail
cd "$(dirname "$0")"
APP=build/Glide.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 \
  -framework AppKit -framework SwiftUI -framework ScreenCaptureKit -framework Speech \
  -framework AVFoundation -framework Carbon -framework ApplicationServices \
  Sources/*.swift -o "$APP/Contents/MacOS/Glide"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - --identifier local.glide.app "$APP"
echo "Built $APP"
if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  rm -rf ~/Applications/Glide.app
  cp -R "$APP" ~/Applications/Glide.app
  echo "Installed ~/Applications/Glide.app"
fi
