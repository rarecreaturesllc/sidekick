#!/bin/bash
# A blocked pipe models open(2) waiting on a macOS file-access decision.
# No scheduler, real objective, application control or permission is required.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
  Sources/LiveRoute.swift Sources/LiveGrammar*.swift Sources/LiveNativeCatalog.swift \
  Sources/LiveObjective.swift Sources/LiveQueue.swift Sources/LiveLedger.swift \
  Sources/LiveInteraction.swift Sources/LiveInteractionScene.swift Tests/LiveFileInspectionChecks.swift \
  -o "$work/check"
"$work/check"
