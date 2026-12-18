#!/bin/bash
# Pure routing, request parsing, plan validation and synthetic local file checks.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
swiftc -parse-as-library -swift-version 5 -enable-bare-slash-regex \
  Sources/LiveRoute.swift Sources/LiveGrammar*.swift Sources/LiveNativeCatalog.swift \
  Sources/LiveObjective.swift Sources/LiveQueue.swift Sources/LiveLedger.swift \
  Sources/LiveInteraction.swift Sources/LiveInteractionScene.swift Tests/LiveSafetyCorpus.swift \
  -o .build/bench-live-safety
.build/bench-live-safety
