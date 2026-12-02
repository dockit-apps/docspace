#!/bin/sh
# Builds DocSpace.app (size-optimized, stripped, ad-hoc signed).
# Usage: ./build.sh            -> build/DocSpace.app
#        ./build.sh install    -> also copies it to /Applications
set -e
cd "$(dirname "$0")"

APP=build/DocSpace.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -Osize -wmo -swift-version 5 \
  -target "$(uname -m)-apple-macos13.0" \
  -Xlinker -dead_strip \
  Sources/main.swift -o "$APP/Contents/MacOS/DocSpace"

strip -x "$APP/Contents/MacOS/DocSpace"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"

echo "Built $APP ($(du -sh "$APP" | cut -f1))"

if [ "$1" = "install" ]; then
  pkill -x DocSpace 2>/dev/null || true
  while pgrep -x DocSpace >/dev/null; do sleep 0.1; done
  rm -rf /Applications/DocSpace.app
  cp -R "$APP" /Applications/
  sleep 1; open /Applications/DocSpace.app || { sleep 2; open /Applications/DocSpace.app; }
  echo "Installed to /Applications/DocSpace.app"
fi
