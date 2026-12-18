#!/bin/bash
# Run against the supplied scheduler folder. The only access to that folder
# is reading its fixture sources + checking metadata and seed bundle headers.
set -euo pipefail
cd "$(dirname "$0")/.."
sourceRoot=${1:?Pass the supplied objective folder}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
/usr/bin/python3 -IB scripts/test-live-queue-fixture.py "$sourceRoot" "$work"
(
  cd "$work"
  env -i PATH=/usr/bin:/bin LANG=en_US.UTF-8 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    /usr/bin/python3 -B test_manager.py >test.log 2>&1 || { cat test.log; exit 1; }
  tail -4 test.log
)
swiftc -swift-version 5 -warnings-as-errors Sources/LiveQueue.swift Tests/LiveQueueChecks.swift -o "$work/test-live-queue"
"$work/test-live-queue" "$sourceRoot" "$work"
