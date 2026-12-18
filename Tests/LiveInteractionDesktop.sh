#!/bin/bash
# Build only. To run opt-in tests, open the returned app and approve its exact
# bundle ID in the Sidekick desktop test. No fixture is included in Sidekick.
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/.build/Sidekick Conversation Fixture.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>org.sidekick.testing.conversation</string>
  <key>CFBundleName</key><string>Sidekick Conversation Fixture</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleExecutable</key><string>ConversationFixture</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
xcrun swiftc -parse-as-library -swift-version 5 -O Tests/LiveInteractionDesktop.swift \
  -o "$app/Contents/MacOS/ConversationFixture"
# Finder may add metadata to an existing fixture between builds.
xattr -d com.apple.FinderInfo "$app" 2>/dev/null || true
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
