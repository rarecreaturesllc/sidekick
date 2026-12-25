#!/bin/bash
# Local by default. Use scripts/release.sh for Developer ID distribution. Do not register input sources or modify an installed copy.
set -euo pipefail
cd "$(dirname "$0")"
configuration=${CONFIGURATION:-release}
swift build -c "$configuration" --product Sidekick
bin="$(swift build -c "$configuration" --show-bin-path)/Sidekick"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
app="$work/Sidekick.app"
resources="$app/Contents/Resources"
icons="$work/Sidekick.iconset"
mkdir -p "$app/Contents/"{MacOS,Resources,Frameworks} "$icons"
swift scripts/icon.swift "$work"
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        suffix=""
        if [[ $scale == 2 ]]; then suffix="@2x"; fi
        sips -z $((size*scale)) $((size*scale)) "$work/icon.png" --out "$icons/icon_${size}x${size}${suffix}.png" >/dev/null
    done
done
iconutil -c icns "$icons" -o "$resources/Sidekick.icns"
sips -s format tiff -z 32 32 "$work/template.png" --out "$resources/Orb.tiff" >/dev/null
cp "$bin" "$app/Contents/MacOS/Sidekick"
cp scripts/mlx-dictation.py scripts/live-reason.py scripts/sidekick-mcp.py scripts/model-sandbox.sb "$resources/"
cp Info.plist "$app/Contents/"
cp .build/checkouts/FluidAudio/LICENSE "$resources/FluidAudio-LICENSE.txt"
cp ThirdParty/Handy-LICENSE.txt "$resources/"
framework="$app/Contents/Frameworks/Sparkle.framework"
ditto --norsrc --noextattr "$(dirname "$bin")/Sparkle.framework" "$framework"
cp .build/artifacts/sparkle/Sparkle/LICENSE "$resources/Sparkle-LICENSE.txt"
codesign --verify --deep --strict "$framework"
if [[ -n "${SIDEKICK_SIGN_ID:-}" ]]; then
  version="$framework/Versions/B"
  for nested in "$version"/XPCServices/*.xpc "$version/Autoupdate" "$version/Updater.app" "$framework"; do
    ./scripts/sign.sh code "$nested"
  done
  codesign --verify --deep --strict "$framework"
fi
./scripts/bundle-uninstaller.sh "$app"
./scripts/bundle-launcher.sh "$app"
./scripts/bundle-brain.sh "$resources"
./scripts/sign.sh code --entitlements Sidekick.entitlements "$app"
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent --norsrc "$app" "$work/Sidekick.zip"
mkdir "$work/check"
ditto -x -k "$work/Sidekick.zip" "$work/check"
codesign --verify --deep --strict "$work/check/Sidekick.app"
# Replace the build output as a unit so stale Python packages can't survive.
if [[ -e .build/Sidekick.app ]]; then mv .build/Sidekick.app "$work/previous.app"; fi
mv "$work/check/Sidekick.app" .build/
mv "$work/Sidekick.zip" .build/
echo "Built and verified .build/Sidekick.app and .build/Sidekick.zip ($configuration)"
