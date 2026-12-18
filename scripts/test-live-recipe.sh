#!/bin/bash
# Tests only a temporary synthetic package. The private app-data root is also
# redirected into the fixture, so no build logs land in the installed app.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
{
  echo 'import Foundation'
  echo 'import CryptoKit'
  echo 'import Darwin'
  echo 'enum LiveRouter {'
  sed -n '/^  static let credentialNames = /p' Sources/LiveGrammar.swift
  echo '}'
  sed -n '/^struct LiveFailure:/,/^}$/p; /^enum LiveFiles {/,/^}$/p' Sources/LiveObjective.swift |
    sed 's#^  static let root = .*#  static let root = Bundle.main.resourceURL!.resolvingSymlinksInPath().appending(path: "fixture-logs")#'
} > "$work/Files.swift"
grep -q 'static let root = .*fixture-logs' "$work/Files.swift"
swiftc -swift-version 5 -warnings-as-errors "$work/Files.swift" Sources/LiveRecipe.swift \
    Tests/LiveRecipeChecks.swift -o "$work/check"
"$work/check"
