#!/bin/bash
# Builds Hestia.app (Touch Bar brightness control for the menu bar) next to this script.
# SPDX-License-Identifier: GPL-3.0-or-later
set -e
cd "$(dirname "$0")"
APP=Hestia.app
mkdir -p "$APP/Contents/MacOS"
cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.hestia.TouchBarBrightness</string>
  <key>CFBundleName</key><string>Hestia</string>
  <key>CFBundleDisplayName</key><string>Hestia: Touch Bar Brightness</string>
  <key>CFBundleExecutable</key><string>Hestia</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>GPL-3.0-or-later</string>
</dict></plist>
PLIST
clang -fobjc-arc -O2 -Wall -framework Cocoa -framework ServiceManagement -framework IOKit Hestia.m -o "$APP/Contents/MacOS/Hestia"
# Same binary under its own name: the guardian that restores the bar if the app dies (own name, so killing the app by name spares it)
cp "$APP/Contents/MacOS/Hestia" "$APP/Contents/MacOS/HestiaGuard"
codesign --force --sign - "$APP/Contents/MacOS/HestiaGuard"
codesign --force --sign - "$APP"
echo "Built $PWD/$APP"
