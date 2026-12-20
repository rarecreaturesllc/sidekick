#!/bin/bash
# Offline Live regressions. Only fake process, capture, recognition and input edges.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
for part in Approval Dispatch Display Lifecycle Sound Speech Startup; do
  /usr/bin/python3 -IB "Tests/Live${part}Properties.py"
done
/bin/bash scripts/test-live-engine.sh --focus-only
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -parse-as-library -swift-version 5 -enable-bare-slash-regex -j 2 \
  Sources/Live{Grammar,Route,NativeCatalog}.swift Tests/LiveGrammarChecks.swift -o "$work/grammar"
"$work/grammar"
xcrun swift test --package-path Freefall/app --disable-automatic-resolution -j 2 \
  --filter liveHeldRegression 2>&1 | tee "$work/held.log"
for test in ChordOwnership PointerDrift UnicodeFocusDrift; do
  grep -Fq "liveHeldRegression${test}" "$work/held.log"
done
if command -v z3 >/dev/null; then
  z3 -T:12 -smt2 Tests/LiveDriveInvariants.smt2 | tee "$work/drive"
  results="$(grep -E '^(sat|unsat|unknown)$' "$work/drive" | paste -sd ' ' -)"
  [[ "$results" = 'unsat unsat unsat unsat sat unsat sat' ]]
else
  echo 'Skipped the optional symbolic checks. Z3 was unavailable.'
fi
