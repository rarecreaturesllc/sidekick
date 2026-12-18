#!/bin/bash
# Build and test a signed local update. No uploads, DMG or release.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${SIDEKICK_SIGN_ID:-}" ]]; then
  SIDEKICK_SIGN_ID=$(security find-identity -v -p codesigning | awk '/"Developer ID Application:/ {print $2}')
fi
[[ "$SIDEKICK_SIGN_ID" =~ ^[0-9a-fA-F]{40}$ ]] || { echo "Choose one Developer ID Application identity via SIDEKICK_SIGN_ID."; exit 1; }
export SIDEKICK_SIGN_ID
export CONFIGURATION=release
./build.sh
TEST_PARAKEET="${TEST_PARAKEET:-1}" ./check.sh --existing-archive
./scripts/installer.sh
