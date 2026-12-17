#!/bin/bash
set -euo pipefail
mode=$1
shift
if [[ -n "${SIDEKICK_SIGN_ID:-}" ]]; then
  codesign --force --options runtime --timestamp --sign "$SIDEKICK_SIGN_ID" "$@"
elif [[ "$mode" == helper ]]; then
  codesign --timestamp=none --sign "${SIDEKICK_HELPER_SIGN_ID:--}" "$@"
else
  codesign --force --sign - "$@"
fi
