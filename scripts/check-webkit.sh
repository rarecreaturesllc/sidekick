#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -f "$work/check-webkit"; rmdir "$work"' EXIT
xcrun clang -fobjc-arc -mmacosx-version-min=26.0 -I InputBridge/include \
  -framework Cocoa -framework WebKit -framework InputMethodKit \
  InputBridge/InputBridge.m Tests/WebKitChecks.m -o "$work/check-webkit"
"$work/check-webkit"
