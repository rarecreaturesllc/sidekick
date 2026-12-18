#!/bin/bash
# Explicit distribution workflow. This sends the three signed artifacts to Apple.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/distribution-env.sh
export SIDEKICK_DMG_DIR=.build/distribution
xcrun notarytool history "${auth[@]}" --output-format json >/dev/null
if [[ "${1:-}" != "--signed-app" ]]; then
  ./build.sh
fi
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto -x -k .build/Sidekick.zip "$stage"
codesign --verify --deep --strict '-R=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$stage/Sidekick.app"
./scripts/check-no-harness.sh "$stage/Sidekick.app"
"$stage/Sidekick.app/Contents/Resources/brain/python/bin/python3" -IB scripts/test-mlx.py
"$stage/Sidekick.app/Contents/Resources/brain/python/bin/python3" -IB scripts/test-mlx-dictation.py
./scripts/notarize.sh .build/Sidekick.zip
./scripts/staple-archive.sh Sidekick
./scripts/installer.sh
./scripts/notarize.sh ".build/Install Sidekick.zip"
./scripts/staple-archive.sh "Install Sidekick"
./scripts/dmg.sh
./scripts/notarize.sh "$SIDEKICK_DMG_DIR/Sidekick.dmg"
./scripts/verify-distribution.sh
