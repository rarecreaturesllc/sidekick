#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
name=${1:?Expected app name}
case "$name" in "Sidekick"|"Install Sidekick") ;; *) exit 1 ;; esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
archive=".build/$name.zip"
ditto -x -k "$archive" "$work"
app="$work/$name.app"
staple() {
  for delay in 0 5 15 30; do
    sleep "$delay"
    if xcrun stapler staple "$1"; then break; fi
  done
  xcrun stapler validate "$1"
  codesign --verify --deep --strict "$1"
  spctl --assess --type execute --verbose=2 "$1"
}
if [[ "$name" == Sidekick ]]; then
  helpers="$app/Contents/Helpers"
  launcher="$helpers/Sidekick Launcher.app"
  staple "$helpers/Uninstall Sidekick.app"
  staple "$launcher/Contents/Helpers/Uninstall Sidekick.app"
  staple "$launcher"
fi
staple "$app"
syspolicy_check distribution "$app"
ditto -c -k --keepParent --norsrc "$app" "$work/$name.zip"
mv "$work/$name.zip" "$archive"
