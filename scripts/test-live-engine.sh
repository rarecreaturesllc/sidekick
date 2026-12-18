#!/bin/bash
# Isolated, virtual-clock engine integration. No production account, app or inbox.
set -euo pipefail
cd "$(dirname "$0")/.."
sourceRoot=${1:?Pass the supplied scheduler folder}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
umask 077
# Use the app's exact value types and lease without linking the Freefall desktop
# input tap, user event monitors, or application launch code into this test.
{
  echo 'import Foundation'
  echo 'import IOKit.pwr_mgt'
  sed -n '/^struct LiveNativeResult:/,/^}$/p' Sources/LiveNative.swift
  sed -n '/^struct LivePerformance:/,/^}$/p; /^@MainActor final class LiveWakeLease /,/^}$/p' Sources/LiveRuntime.swift
} > "$work/Runtime.swift"
swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
  Sources/Live{Grammar,Route,NativeCatalog,Interaction,InteractionScene,Queue,Objective,Ledger,ObjectiveEngine,Handoff,Steps}.swift \
  Sources/LiveWorkflow*.swift "$work/Runtime.swift" Tests/LiveEngineChecks.swift -o "$work/check"
case "$sourceRoot" in
  --evidence-only|--focus-only) "$work/check" "$sourceRoot" ;;
  *)
    mkdir "$work/queue"
    /usr/bin/python3 -IB scripts/test-live-queue-fixture.py "$sourceRoot" "$work/queue"
    "$work/check" "$work/queue" ;;
esac
