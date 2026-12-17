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
"$app/Contents/Resources/brain/python/bin/python3" -IB -m unittest discover -s Freefall/tests -p test_instant_sidekick.py
HF_HUB_OFFLINE=1 "$app/Contents/Resources/brain/python/bin/python3" -IB scripts/test-mlx.py
cmp scripts/mlx-dictation.py "$app/Contents/Resources/mlx-dictation.py"
HF_HUB_OFFLINE=1 "$app/Contents/Resources/brain/python/bin/python3" -IB scripts/test-mlx-dictation.py
"$app/Contents/MacOS/Sidekick" --check-input
say -v Samantha -o "$work/fixture.aiff" 'Please schedule the meeting for Tuesday morning at ten. [[slnc 1400]] Remember to bring your laptop and your notes. [[slnc 1200]] Thank you for your help.'
"$app/Contents/MacOS/Sidekick" --test-audio "$work/fixture.aiff"
"$app/Contents/MacOS/Sidekick" --test-live
"$app/Contents/MacOS/Sidekick" --test-diagnostics
if [[ "${TEST_PARAKEET:-0}" == 1 ]]; then
    say -v Samantha -r 300 -o "$work/yes.aiff" 'Yes.'
    "$app/Contents/MacOS/Sidekick" --test-parakeet "$work/fixture.aiff"
fi
