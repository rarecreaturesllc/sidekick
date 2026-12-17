#!/bin/bash
set -euo pipefail
app="${1:?Sidekick.app path required}"
launcher="$app/Contents/Helpers/Sidekick Launcher.app"
mkdir -p "$launcher/Contents/"{MacOS,Resources,Helpers}
swiftc -swift-version 6 -warnings-as-errors -O -target arm64-apple-macos26.0 Launcher/main.swift -o "$launcher/Contents/MacOS/Sidekick"
cp "$app/Contents/Resources/Sidekick.icns" "$launcher/Contents/Resources/"
ditto "$app/Contents/Helpers/Uninstall Sidekick.app" "$launcher/Contents/Helpers/Uninstall Sidekick.app"
cat > "$launcher/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.rarecreaturesllc.sidekick</string>
<key>CFBundleExecutable</key><string>Sidekick</string>
<key>CFBundleName</key><string>Sidekick</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>Sidekick.icns</string>
<key>CFBundleVersion</key><string>$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")</string>
<key>CFBundleShortVersionString</key><string>$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
./scripts/sign.sh helper "$launcher"
codesign --verify --deep --strict "$launcher"
