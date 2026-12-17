#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 6 Sources/ModelDownload.swift Sources/ModelDownloadCatalog.swift \
    Tests/ModelDownloadChecks.swift -o "$work/check-download"
"$work/check-download"
