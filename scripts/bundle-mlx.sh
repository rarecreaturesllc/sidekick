#!/bin/bash
# Add only the local Gemma inference stack to the staged CPython runtime.
# Run after staging brain, before signing nested Mach-O files.
set -euo pipefail
resources=${1:?Pass Sidekick.app/Contents/Resources}
root="$(cd "$(dirname "$0")/.." && pwd)"
python="$resources/brain/python/bin/python3"
site="$resources/brain/python/lib/python3.13/site-packages"
[[ -x "$python" && -d "$site" ]] || { echo 'Stage the Freefall brain first.' >&2; exit 1; }
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
uv pip install --python "$python" --target "$stage" --link-mode copy \
  --no-deps --only-binary :all: --require-hashes -r "$root/scripts/mlx-lock.txt"
# Do not bundle build-machine entry points, including the MLX-VLM server CLI.
rm -rf "$stage/bin"
ditto "$stage" "$site"
HF_HUB_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1 "$python" -IB - <<'PY'
import mlx.core as mx
from mlx_vlm import apply_chat_template, load, stream_generate
from mlx_vlm.models.gemma4.processing_gemma4 import Gemma4ImageProcessor
from PIL import Image
assert mx.sum(mx.arange(5)).item() == 10
Gemma4ImageProcessor()(images=[Image.new("RGB", (64, 64))])
PY
HF_HUB_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1 "$python" -IB "$root/scripts/test-mlx.py"
