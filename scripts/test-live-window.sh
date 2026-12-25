#!/bin/bash
# Opt-in, local-only. Use the bundled runtime and an already downloaded model.
set -euo pipefail
model=$(cd "${1:?Pass a local model directory}" && pwd)
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
test -f "$model/config.json"
runtime=${SIDEKICK_TEST_BRAIN:-"$PWD/.build/Sidekick.app/Contents/Resources/brain"}
ln -s "$(cd "$runtime" && pwd)" "$work/brain"
ln -s "$PWD/scripts/live-reason.py" "$work/live-reason.py"
ln -s "$PWD/scripts/model-sandbox.sb" "$work/model-sandbox.sb"
swift test --package-path Freefall/app --filter ObservationHistoryTests
lib=$(swift build --package-path Freefall/app --show-bin-path)
if [[ -f "$lib/libFreefallClient.a" ]]; then
    flags=(-I "$lib" -L "$lib" -lFreefallClient -lFreefallCore)
else
    flags=(-I "$lib/Modules" "$lib"/Freefall{Client,Core}.build/*.swift.o)
fi
{ echo 'import Foundation'; sed -n '/^struct LiveFailure:/,/^}$/p' Sources/LiveObjective.swift; } > "$work/Failure.swift"
swiftc -parse-as-library -swift-version 5 "${flags[@]}" Sources/Live{Reason,VisualRead,NativeCatalog,Exchange}.swift \
    "$work/Failure.swift" Tests/LiveWindowChecks.swift -o "$work/check"
"$work/check" "$model"
