#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
mount="$work/volume"
cleanup() {
  if [[ -d "$mount" ]]; then hdiutil detach "$mount" -quiet || return; fi
  rm -rf "$work"
}
trap cleanup EXIT
image=.build/distribution/Sidekick.dmg
for delay in 0 5 15 30; do
  sleep "$delay"
  if xcrun stapler staple "$image"; then break; fi
done
xcrun stapler validate "$image"
codesign --verify --strict "$image"
spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
hdiutil verify "$image" -quiet
(cd .build/distribution && shasum -a 256 Sidekick.dmg > Sidekick.dmg.sha256)
hdiutil attach "$image" -readonly -nobrowse -noautoopen -mountpoint "$mount" -quiet
installer="$mount/Install Sidekick.app"
payload="$installer/Contents/Resources/Sidekick.zip"
cmp "$payload" .build/Sidekick.zip
ditto -x -k "$payload" "$work"
app="$work/Sidekick.app"
launcher="$app/Contents/Helpers/Sidekick Launcher.app"
team=$(codesign -dv "$installer" 2>&1 | sed -n 's/^TeamIdentifier=//p')
[[ "$team" =~ ^[A-Z0-9]{10}$ ]]
for target in "$installer" "$app" "$launcher" "$launcher/Contents/Helpers/Uninstall Sidekick.app" "$app/Contents/Helpers/Uninstall Sidekick.app"; do
  codesign --verify --deep --strict "-R=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\"" "$target"
  xcrun stapler validate "$target"
  spctl --assess --type execute --verbose=2 "$target"
  syspolicy_check distribution "$target"
done
hash=$(plutil -extract SidekickPayloadHash raw "$installer/Contents/Info.plist")
codesign --verify --strict "-R=cdhash H\"$hash\"" "$app"
hdiutil detach "$mount" -quiet
mkdir -p dist
cp "$image" dist/.Sidekick.dmg.tmp
cmp "$image" dist/.Sidekick.dmg.tmp
mv dist/.Sidekick.dmg.tmp dist/Sidekick.dmg
cp ".build/Install Sidekick.zip" "dist/Install Sidekick.zip"
(cd dist && shasum -a 256 Sidekick.dmg > Sidekick.dmg.sha256 && shasum -a 256 -c Sidekick.dmg.sha256)
xcrun stapler validate dist/Sidekick.dmg
