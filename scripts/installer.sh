#!/bin/bash
# Build and test the local installer. No installation, registration or upload during build.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="$work/Install Sidekick.app"
payload="$work/Sidekick.app"
archive=".build/Sidekick.zip"
ditto -x -k "$archive" "$work"
codesign --verify --deep --strict "$payload"
hash=$(codesign -dvvv "$payload" 2>&1 | sed -n 's/^CDHash=//p')
test "${#hash}" -eq 40
swiftc -warnings-as-errors Installer/Install.swift Sources/UninstallPlan.swift Tests/InstallerChecks.swift Tests/UninstallChecks.swift -o "$work/check-install"
# Use a tiny signed successor for upgrade and negative paths. The first install
# still exercises the full shipping archive in an isolated temporary Library.
fixture="$work/fixture/Sidekick.app"
mkdir -p "$fixture/Contents/MacOS"
cp "$work/check-install" "$fixture/Contents/MacOS/Sidekick"
cat > "$fixture/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.rarecreaturesllc.inputmethod.sidekick</string>
<key>CFBundleExecutable</key><string>Sidekick</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
launcher="$fixture/Contents/Helpers/Sidekick Launcher.app"
mkdir -p "$fixture/Contents/Helpers"
ditto "$payload/Contents/Helpers/Sidekick Launcher.app" "$launcher"
plutil -insert UpgradeTest -bool true "$launcher/Contents/Info.plist"
codesign --sign - --force "$launcher"
codesign --sign - --force "$fixture"
fixture_hash=$(codesign -dvvv "$fixture" 2>&1 | sed -n 's/^CDHash=//p')
ditto -c -k --keepParent --norsrc "$fixture" "$work/fixture.zip"
"$work/check-install" "$archive" "$hash" "$work/fixture.zip" "$fixture_hash"
mkdir -p "$app/Contents/"{MacOS,Resources}
cp "$archive" "$payload/Contents/Resources/Sidekick.icns" "$app/Contents/Resources/"
swiftc -swift-version 6 -warnings-as-errors -O -target arm64-apple-macos26.0 Installer/*.swift -o "$app/Contents/MacOS/Installer"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.rarecreaturesllc.sidekick.installer</string>
<key>CFBundleExecutable</key><string>Installer</string>
<key>CFBundleName</key><string>Install Sidekick</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>Sidekick.icns</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>SidekickPayloadHash</key><string>$hash</string>
</dict></plist>
PLIST
for key in CFBundleShortVersionString CFBundleVersion; do
  plutil -insert "$key" -string "$(plutil -extract "$key" raw "$payload/Contents/Info.plist")" "$app/Contents/Info.plist"
done
./scripts/sign.sh code "$app"
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent --norsrc "$app" ".build/Install Sidekick.zip"
if [[ -e .build/Install\ Sidekick.app ]]; then mv ".build/Install Sidekick.app" "$work/previous.app"; fi
mv "$app" .build/
echo "Verified .build/Install Sidekick.app"
