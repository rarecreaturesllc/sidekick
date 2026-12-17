#!/bin/bash
set -euo pipefail
resources=${1:?Pass Sidekick.app/Contents/Resources}
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
key=$(find Freefall/src Freefall/scripts Freefall/pyproject.toml -type f \( -name '*.py' -o -name '*.toml' -o -name '*.txt' \) ! -path '*.egg-info/*' | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256 | cut -d' ' -f1)
cache="$root/.build/brain-$key.app"
if [[ ! -f "$cache/complete" ]]; then
  uv run --no-project --python 3.13 python Freefall/scripts/dmg_brain.py stage --app "$cache" --cache "$root/.build/brain-cache"
  touch "$cache/complete"
fi
ditto "$cache/Contents/Resources/brain" "$resources/brain"
./scripts/bundle-mlx.sh "$resources"
cp Freefall/LICENSE "$resources/Freefall-LICENSE.txt"
uv run --no-project --python 3.13 python -B - "$resources/brain" <<'PY'
from pathlib import Path
import os, sys, subprocess, concurrent.futures, time
sys.path.insert(0, 'Freefall/scripts')
from dmg_brain import macho_files, codesign_args, brain_entitlements
libs, exes = macho_files(Path(sys.argv[1]))
identity = os.getenv("SIDEKICK_SIGN_ID") or None
def sign(path):
    for attempt in range(3):
        result = subprocess.run(codesign_args(identity) + [path], capture_output=True, text=True)
        if not result.returncode:
            return
        if attempt == 2:
            raise RuntimeError(result.stderr)
        time.sleep(2 ** attempt)
with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
    list(pool.map(sign, libs))
subprocess.run(codesign_args(identity,brain_entitlements(not identity,Path('.build')))+exes,check=True)
print(f"Signed {len(libs)} libraries and {len(exes)} executables")
PY
