#!/bin/bash
# Disposable private records only. No scheduler, event taps, live apps or user data.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
work=$(mktemp -d)
trap 'rm -f "$work/check" "$work/Runtime.swift"; rmdir "$work"' EXIT
{
  echo 'import Foundation'
  echo 'import IOKit.pwr_mgt'
  sed -n '/^struct LiveNativeResult:/,/^}$/p' Sources/LiveNative.swift
  sed -n '/^struct LivePerformance:/,/^}$/p; /^@MainActor final class LiveWakeLease /,/^}$/p' Sources/LiveRuntime.swift
} > "$work/Runtime.swift"
swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
  Sources/Live{Grammar,Route,NativeCatalog,Interaction,InteractionScene,Queue,Objective,Ledger,ObjectiveEngine,Handoff,Steps}.swift \
  Sources/LiveWorkflow*.swift "$work/Runtime.swift" Tests/LiveArchiveChecks.swift -o "$work/check"
"$work/check"
