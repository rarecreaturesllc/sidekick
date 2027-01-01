#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# CI runs the native fixtures without packaging, speech synthesis or input registration.
run_checks() {
    python3 -IB scripts/test-sidekick-mcp.py
    for test in Tests/Live*Properties.py; do python3 -IB "$test"; done
    swiftc -swift-version 5 -parse-as-library Sources/Live{Grammar,Route,NativeCatalog,Queue,Objective,PlanBuilder,VisualRead}.swift Tests/LivePlanChecks.swift -o "$work/check-plan"
    "$work/check-plan"
    # The grammar's offline checks (also in scripts/test-live-properties.sh).
    xcrun swiftc -parse-as-library -swift-version 5 -enable-bare-slash-regex -j 2 \
        Sources/Live{Grammar,Route,NativeCatalog}.swift Tests/LiveGrammarChecks.swift -o "$work/check-grammar"
    "$work/check-grammar"
    swiftc -parse-as-library -swift-version 5 \
        Sources/Live{Grammar,Route,NativeCatalog,FollowUp}.swift Tests/LiveFollowUpChecks.swift -o "$work/check-followup"
    "$work/check-followup"
    ./scripts/check-webkit.sh
    ./scripts/check-model-download.sh
    swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
        Sources/LivePointer.swift Tests/LivePointerChecks.swift -o "$work/check-pointer"
    "$work/check-pointer"
    ./scripts/test-live-reason.sh
    swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
        Sources/Live{NativeCatalog,VisualRead}.swift Tests/LiveVisualReadChecks.swift -o "$work/check-vision"
    "$work/check-vision"
    # The one dictation rule set that needs no app: extract it from the sources that ship.
    {
        sed -n '/^struct EditorTreeRequest {/,/^}$/p' Sources/Insertion.swift
        echo 'enum Routes {'
        sed -n '/^  static func chatEditor(/,/^  }$/p; /^  static func typedEditor(/,/^  }$/p' Sources/DirectInsertion.swift
        echo '}'
    } > "$work/EditorTree.swift"
    swiftc -parse-as-library -swift-version 5 -warnings-as-errors "$work/EditorTree.swift" Tests/EditorTreeChecks.swift -o "$work/check-editor"
    "$work/check-editor"
    uv run --no-project --python 3.13 --with-editable ./Freefall \
        python -B -m unittest discover -s Freefall/tests
    # FreefallCore whole, and the client suites that use fakes instead of a window, a microphone or a permission.
    swift test --package-path Freefall/app --disable-automatic-resolution --filter '^FreefallCoreTests\.' \
        --filter '/(ApplicationNames|BrainAnswer|BrainProcess|ChangedCells|Client|ExactWindow|FlightDispatch|FrameGateCoverage|FrameGateDrift|Guide|InstantClient|KeyBinding|ObservationHistory|PointerApproach|ProtectedFrontHold|ReturnApproval|SampleStall|SecureFieldMask|YieldToUser)Tests\.swift'
}
if [[ "${1:-}" == "--ci" ]]; then
    swift build --disable-automatic-resolution
    run_checks
    exit 0
fi

if [[ "${1:-}" != "--existing-archive" ]]; then ./build.sh; fi
run_checks
# Give checks their own bundle, defaults, and IMK name. No registration or keyboard switch.
ditto -x -k .build/Sidekick.zip "$work"
app="$work/Sidekick.app"
identity="com.rarecreaturesllc.inputmethod.sidekick.check.$(uuidgen)"
for key in CFBundleIdentifier TISInputSourceID; do
    plutil -replace "$key" -string "$identity" "$app/Contents/Info.plist"
done
plutil -replace InputMethodConnectionName -string "${identity}_Connection" "$app/Contents/Info.plist"
codesign --force --sign - --entitlements Sidekick.entitlements "$app"
codesign --verify --strict --deep "$app"
./scripts/check-no-harness.sh "$app"
"$app/Contents/Resources/brain/python/bin/python3" -IB -m unittest discover -s Freefall/tests -p test_instant_sidekick.py
HF_HUB_OFFLINE=1 "$app/Contents/Resources/brain/python/bin/python3" -IB scripts/test-mlx.py
cmp scripts/mlx-dictation.py "$app/Contents/Resources/mlx-dictation.py"
cmp scripts/sidekick-mcp.py "$app/Contents/Resources/sidekick-mcp.py"
swiftc -swift-version 5 -parse-as-library Sources/Live{Grammar,Route,NativeCatalog,Queue,Objective,MCP}.swift Tests/LiveMCPChecks.swift -o "$work/check-mcp"
"$work/check-mcp" "$app/Contents/Resources"
cmp scripts/model-sandbox.sb "$app/Contents/Resources/model-sandbox.sb"
./scripts/test-model-sandbox.sh "$app/Contents/Resources/brain"
cmp scripts/live-reason.py "$app/Contents/Resources/live-reason.py"
HF_HUB_OFFLINE=1 "$app/Contents/Resources/brain/python/bin/python3" -IB scripts/test-mlx-dictation.py
"$app/Contents/MacOS/Sidekick" --check-input
say -v Samantha -o "$work/fixture.aiff" 'Please schedule the meeting for Tuesday morning at ten. [[slnc 1400]] Remember to bring your laptop and your notes. [[slnc 1200]] Thank you for your help.'
"$app/Contents/MacOS/Sidekick" --test-audio "$work/fixture.aiff"
"$app/Contents/MacOS/Sidekick" --test-live
./scripts/test-planner-start.sh "$app"
./scripts/test-live-engine.sh --focus-only
# Exercise the same conversation driver against isolated AppKit controls.
# This test never opens a real chat or controls the user's desktop.
swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
    Sources/LiveInteraction{,Scene}.swift Tests/LiveInteractionFixture.swift -o "$work/check-conversations"
"$work/check-conversations"
swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
    Sources/LiveInteraction{,Scene}.swift Tests/LiveReceiptChecks.swift -o "$work/check-receipts"
"$work/check-receipts"
"$app/Contents/MacOS/Sidekick" --bench-live
"$app/Contents/MacOS/Sidekick" --test-diagnostics
if [[ "${TEST_PARAKEET:-0}" == 1 ]]; then
    say -v Samantha -r 300 -o "$work/yes.aiff" 'Yes.'
    "$app/Contents/MacOS/Sidekick" --test-parakeet "$work/fixture.aiff"
fi
