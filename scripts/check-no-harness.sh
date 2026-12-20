#!/bin/bash
# The Live test harness (Sources/LiveHarness.swift, scripts/live-harness.sh) can
# stand in for the user's consent and approval clicks. It must never reach a
# build that ships. Usage: scripts/check-no-harness.sh PATH/Sidekick.app
set -euo pipefail
cd "$(dirname "$0")/.."
app=${1:?usage: check-no-harness.sh Sidekick.app}
# 1. Only the harness script and this check may name the compile flag.
if grep -rIl "SIDEKICK_LIVE_HARNESS" build.sh check.sh Package.swift scripts Freefall/app/Package.swift 2>/dev/null |
  grep -vE '^scripts/(live-harness|check-no-harness)\.sh$'; then
  echo "error: a build script defines or names SIDEKICK_LIVE_HARNESS" >&2; exit 1
fi
# 2. No executable in the bundle carries the harness's symbols or strings.
found=0
while IFS= read -r -d '' file; do
  # Counts, not grep -q: an early exit would break the pipe under pipefail.
  [[ $(file -b "$file" | grep -c "Mach-O" || true) -gt 0 ]] || continue
  if [[ $(strings -a "$file" | grep -cE -- "--live-harness|LiveHarness|harness\.fifo" || true) -gt 0 ]]; then
    echo "error: harness strings in $file" >&2; found=1
  fi
  if [[ $( (nm -a "$file" 2>/dev/null || true) | grep -c "LiveHarness" || true) -gt 0 ]]; then
    echo "error: harness symbols in $file" >&2; found=1
  fi
done < <(find "$app/Contents/MacOS" "$app/Contents/Helpers" -type f -print0 2>/dev/null)
[[ $found == 0 ]] || exit 1
echo "No Live test harness in $app"
