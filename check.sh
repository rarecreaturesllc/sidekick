#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "${1:-}" != "--existing-archive" ]]; then ./build.sh; fi
./scripts/check-webkit.sh
./scripts/check-model-download.sh
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# Give checks their own bundle, defaults, and IMK name. No registration or keyboard switch.
ditto -x -k .build/Sidekick.zip "$work"
app="$work/Sidekick.app"
identity="com.rarecreaturesllc.inputmethod.sidekick.check.$(uuidgen)"
for key in CFBundleIdentifier TISInputSourceID; do
    plutil -replace "$key" -string "$identity" "$app/Contents/Info.plist"
done
plutil -replace InputMethodConnectionName -string "${identity}_Connection" "$app/Contents/Info.plist"
codesign --force --sign - --entitlements Sidekick.entitlements "$app"
codesign --verify --strict --deep "$app"
./scripts/check-no-harness.sh "$app"
"$app/Contents/Resources/brain/python/bin/python3" -IB -m unittest discover -s Freefall/tests -p test_instant_sidekick.py
HF_HUB_OFFLINE=1 "$app/Contents/Resources/brain/python/bin/python3" -IB scripts/test-mlx.py
cmp scripts/mlx-dictation.py "$app/Contents/Resources/mlx-dictation.py"
cmp scripts/live-reason.py "$app/Contents/Resources/live-reason.py"
HF_HUB_OFFLINE=1 "$app/Contents/Resources/brain/python/bin/python3" -IB scripts/test-mlx-dictation.py
"$app/Contents/MacOS/Sidekick" --check-input
say -v Samantha -o "$work/fixture.aiff" 'Please schedule the meeting for Tuesday morning at ten. [[slnc 1400]] Remember to bring your laptop and your notes. [[slnc 1200]] Thank you for your help.'
"$app/Contents/MacOS/Sidekick" --test-audio "$work/fixture.aiff"
"$app/Contents/MacOS/Sidekick" --test-live
./scripts/test-live-engine.sh --focus-only
# The grammar's offline checks (also in scripts/test-live-properties.sh).
xcrun swiftc -parse-as-library -swift-version 5 -enable-bare-slash-regex -j 2 \
    Sources/Live{Grammar,Route,NativeCatalog}.swift Tests/LiveGrammarChecks.swift -o "$work/check-grammar"
"$work/check-grammar"
# Exercise the same conversation driver against isolated AppKit controls.
# This test never opens a real chat or controls the user's desktop.
swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
    Sources/LiveInteraction{,Scene}.swift Tests/LiveInteractionFixture.swift -o "$work/check-conversations"
"$work/check-conversations"
swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
    Sources/LiveInteraction{,Scene}.swift Tests/LiveReceiptChecks.swift -o "$work/check-receipts"
"$work/check-receipts"
swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
    Sources/LivePointer.swift Tests/LivePointerChecks.swift -o "$work/check-pointer"
"$work/check-pointer"
"$app/Contents/MacOS/Sidekick" --bench-live
"$app/Contents/MacOS/Sidekick" --test-diagnostics
if [[ "${TEST_PARAKEET:-0}" == 1 ]]; then
    say -v Samantha -r 300 -o "$work/yes.aiff" 'Yes.'
    "$app/Contents/MacOS/Sidekick" --test-parakeet "$work/fixture.aiff"
fi
