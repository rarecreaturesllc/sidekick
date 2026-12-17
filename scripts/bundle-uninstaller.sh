#!/bin/bash
set -euo pipefail
app="${1:?Sidekick.app path required}"
helper="$app/Contents/Helpers/Uninstall Sidekick.app"
mkdir -p "$helper/Contents/"{MacOS,Resources}
swiftc -swift-version 5 -warnings-as-errors -O -target arm64-apple-macos26.0 Sources/UninstallPlan.swift Uninstaller/main.swift -o "$helper/Contents/MacOS/Uninstall"
cp "$app/Contents/Resources/Sidekick.icns" "$helper/Contents/Resources/"
cat > "$helper/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.rarecreaturesllc.sidekick.uninstaller</string>
<key>CFBundleExecutable</key><string>Uninstall</string>
<key>CFBundleName</key><string>Uninstall Sidekick</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>Sidekick.icns</string>
<key>CFBundleVersion</key><string>$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")</string>
<key>CFBundleShortVersionString</key><string>$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
./scripts/sign.sh helper "$helper"
codesign --verify --deep --strict "$helper"
