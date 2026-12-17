#!/bin/bash
# Submit only explicitly selected Sidekick distribution artifacts.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/distribution-env.sh
artifact=${1:?Expected signed app archive, installer archive, or DMG}
case "$artifact" in
  .build/Sidekick.zip) label=app ;;
  ".build/Install Sidekick.zip") label=installer ;;
  .build/distribution/Sidekick.dmg) label=dmg ;;
  *) echo 'Unexpected submission path.' >&2; exit 1 ;;
esac
mkdir -p .build/notary
key=$(shasum -a 256 "$artifact" | cut -d' ' -f1)
base=".build/notary/$label-$key"
if [[ ! -s "$base.json" ]]; then
  echo "Submitting $label for Apple notarization"
  xcrun notarytool submit "$artifact" "${auth[@]}" --no-wait --output-format json >"$base.tmp"
  plutil -extract id raw "$base.tmp" >/dev/null
  mv "$base.tmp" "$base.json"
fi
id=$(plutil -extract id raw "$base.json")
echo "Checking $label submission $id"
xcrun notarytool wait "$id" "${auth[@]}" --output-format json > "$base.status.json" || true
if [[ "$(plutil -extract status raw "$base.status.json")" != Accepted ]]; then
  xcrun notarytool log "$id" "${auth[@]}" "$base.log.json" || true
  echo "Notarization incomplete. See $base.status.json and $base.log.json" >&2
  exit 1
fi
echo "Apple accepted $label"
