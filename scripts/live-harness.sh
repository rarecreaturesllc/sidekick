#!/bin/bash
# Build a separate "Sidekick Live Test" app for real-Mac Live testing.
# It has its own bundle ID and a private home folder, so it never shares
# preferences, history, diagnostics or receipts with an installed Sidekick,
# and it never registers an input source. Run ./build.sh first.
# Usage: scripts/live-harness.sh build|run|send "COMMAND"|stop
set -euo pipefail
cd "$(dirname "$0")/.."
root=${SIDEKICK_HARNESS_ROOT:-"$HOME/projects/sidekick-audit-fixtures"}
app="$root/SidekickLiveTest.app"
home="$root/home"
fifo="$root/harness.fifo"
log="$root/harness.log"
id=com.rarecreaturesllc.inputmethod.sidekick.livetest
requirement() { codesign -d -r- "$1" 2>/dev/null; }
signer() {
  sign=${SIDEKICK_HARNESS_SIGN_ID:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/{print $2; exit}')}
  [[ -n "$sign" ]] || { echo "No Apple Development signing identity: an unsigned copy would lose its macOS permissions"; exit 1; }
}
case "${1:-}" in
build)
  [[ -d .build/Sidekick.app ]] || { echo "Run ./build.sh first"; exit 1; }
  swift build -c release --product Sidekick --scratch-path .build-harness -Xswiftc -DSIDEKICK_LIVE_HARNESS
  bin="$(swift build -c release --scratch-path .build-harness --show-bin-path)/Sidekick"
  mkdir -p "$root"
  rm -rf "$app.new"
  ditto .build/Sidekick.app "$app.new"
  cp "$bin" "$app.new/Contents/MacOS/Sidekick"
  plist="$app.new/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string "$id" "$plist"
  plutil -replace CFBundleName -string "Sidekick Live Test" "$plist"
  plutil -replace CFBundleDisplayName -string "Sidekick Live Test" "$plist" 2>/dev/null || true
  for key in SUFeedURL SUPublicEDKey InputMethodConnectionName InputMethodServerControllerClass tsInputMethodCharacterRepertoireKey tsInputMethodIconFileKey ComponentInputModeDict TISInputSourceID TISIntendedLanguage; do
    plutil -remove "$key" "$plist" 2>/dev/null || true
  done
  signer
  codesign --force --deep --sign "$sign" --entitlements Sidekick.entitlements "$app.new"
  codesign --verify --deep --strict "$app.new"
  # macOS keeps the privacy grants only for a copy that meets the same requirement.
  if [[ -d "$app" && "$(requirement "$app")" != "$(requirement "$app.new")" && "${SIDEKICK_HARNESS_NEW_GRANTS:-}" != 1 ]]; then
    echo "Kept $app: the new copy is signed differently and would lose its macOS permissions."
    echo "Set SIDEKICK_HARNESS_NEW_GRANTS=1 to replace it anyway."
    rm -rf "$app.new"
    exit 1
  fi
  rm -rf "$app" && mv "$app.new" "$app"
  # Private home: read-only links to already-downloaded model weights only.
  mkdir -p "$home/Library/Application Support/Sidekick/Models" "$home/Library/Application Support/FluidAudio"
  for item in "Sidekick/Models/mlx-community" "FluidAudio/Models"; do
    [[ -e "$HOME/Library/Application Support/$item" && ! -e "$home/Library/Application Support/$item" ]] &&
      ln -s "$HOME/Library/Application Support/$item" "$home/Library/Application Support/$item"
  done
  echo "Built $app (signed: $sign)"
  ;;
quick)
  # Swap in a fresh harness binary without rebuilding the bundle.
  swift build -c release --product Sidekick --scratch-path .build-harness -Xswiftc -DSIDEKICK_LIVE_HARNESS
  cp "$(swift build -c release --scratch-path .build-harness --show-bin-path)/Sidekick" "$app/Contents/MacOS/Sidekick"
  signer
  codesign --force --sign "$sign" --entitlements Sidekick.entitlements "$app"
  ;;
route)
  CFFIXED_USER_HOME="$home" "$app/Contents/MacOS/Sidekick" --live-harness --route
  ;;
ui)
  # The whole app (companion, dashboard, menu bar) in the private home, for recordings.
  [[ -p "$fifo" ]] || mkfifo "$fifo"
  open -g -n "$app" --env CFFIXED_USER_HOME="$home" --stdout "$root/harness.stdout" --stderr "$root/harness.stderr" \
    --args -liveMLX "${SIDEKICK_HARNESS_MODEL:-small}" -completedSetupV2 YES --live-harness --ui --fifo "$fifo" --log "$log"
  ;;
run)
  [[ -p "$fifo" ]] || mkfifo "$fifo"
  # LaunchServices makes the test app its own responsible process for privacy checks.
  open -g -n "$app" --env CFFIXED_USER_HOME="$home" --stdout "$root/harness.stdout" --stderr "$root/harness.stderr" \
    --args -liveMLX "${SIDEKICK_HARNESS_MODEL:-small}" --live-harness --fifo "$fifo" --log "$log"
  ;;
send) shift; printf '%s\n' "$*" > "$fifo" ;;
stop) printf 'quit\n' > "$fifo" ;;
*) echo "usage: $0 build|quick|route|run|ui|send COMMAND|stop"; exit 2 ;;
esac
