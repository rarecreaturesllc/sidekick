#!/bin/bash
# Prepare custom Finder layout with no AppleScript, Finder or user preferences.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
mount="$work/verified"
cleanup() {
  if [[ -d "$mount" ]]; then hdiutil detach "$mount" -quiet || return; fi
  rm -rf "$work"
}
trap cleanup EXIT
app="Install Sidekick.app"
ditto -x -k ".build/Install Sidekick.zip" "$work"
codesign --verify --deep --strict "$work/$app"
cmp "$work/$app/Contents/Resources/Sidekick.zip" .build/Sidekick.zip
"$work/$app/Contents/MacOS/Installer" --background "$work/sky.tiff"
cat > "$work/layout.py" <<'PY'
import os
root = defines["root"]
app = "Install Sidekick.app"
files = [os.path.join(root, app)]
icon = os.path.join(root, app, "Contents", "Resources", "Sidekick.icns")
background = os.path.join(root, "sky.tiff")
window_rect = ((190, 140), (600, 420))
icon_size = 128
text_size = 14
icon_locations = {app: (300, 207)}
PY
dmg="$work/Sidekick.dmg"
uvx --python 3.13 --from dmgbuild==2.0.0 dmgbuild --no-hidpi -s "$work/layout.py" -D "root=$work" Sidekick "$dmg"
if [[ -n "${SIDEKICK_SIGN_ID:-}" ]]; then
  codesign --timestamp --sign "$SIDEKICK_SIGN_ID" --identifier com.rarecreaturesllc.sidekick.diskimage "$dmg"
  codesign --verify --strict "$dmg"
fi
hdiutil verify "$dmg" -quiet
hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mount" -quiet
codesign --verify --deep --strict "$mount/$app"
cmp "$mount/$app/Contents/Resources/Sidekick.zip" .build/Sidekick.zip
test -s "$mount/.DS_Store"
hdiutil detach "$mount" -quiet
out="${SIDEKICK_DMG_DIR:-dist}"
mkdir -p "$out"
mv "$dmg" "$out/Sidekick.dmg"
(cd "$out" && shasum -a 256 Sidekick.dmg > Sidekick.dmg.sha256)
echo "Verified $out/Sidekick.dmg"
