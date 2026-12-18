#!/bin/bash
# Default: deterministic IPC tests. --idle includes the real one-minute idle
# timer. Only --model /local/model loads weights or uses the app's runtime.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mode=${1:---fixture}
case "$mode" in
  --fixture|--idle)
    mkdir -p "$work/brain/python/bin"
    ln -s /usr/bin/python3 "$work/brain/python/bin/python3"
    cat > "$work/live-reason.py" <<'PY'
import json, os, subprocess, sys, time
from pathlib import Path
for line in sys.stdin:
    prompt = json.loads(line)['prompt']
    if prompt == 'abort':
        os._exit(1)
    if prompt == 'stall':
        helper = subprocess.Popen(['/bin/sleep', '5'])
        (Path(sys.argv[1]) / 'helper.pid').write_text(str(helper.pid))
        time.sleep(100)
    if prompt == 'malformed':
        print('not JSON', flush=True)
    elif prompt == 'truncated':
        print('{"error":"length"}', flush=True)
    elif prompt == 'overflow':
        print('x' * 200000, flush=True)
    else:
        print(json.dumps(dict(text=str(os.getpid()), inputTokens=5,
                              outputTokens=2, peakMiB=40, totalMS=1)), flush=True)
PY
    ;;
  --model)
    test -d "${2:?Provide an installed model directory}"
    ln -s "$PWD/.build/Sidekick.app/Contents/Resources/brain" "$work/brain"
    ln -s "$PWD/scripts/live-reason.py" "$work/live-reason.py"
    "$work/brain/python/bin/python3" -IB - "$work" <<'PY'
import sys
from pathlib import Path
from PIL import Image, ImageFont, ImageDraw

font = ImageFont.truetype('/System/Library/Fonts/Helvetica.ttc', 32)
for width, kind in [(850, 'JPEG'), (1700, 'PNG')]:
    image = Image.new('RGB', (width, 480), 'white')
    draw = ImageDraw.Draw(image)
    draw.text((100, 80), 'Fixture   /   Projects', font=font, fill='black')
    draw.rounded_rectangle([80, 170, 620, 270], 12, fill='#1f66b0')
    draw.text((120, 202), 'READY  -  ORCHID 725', font=font, fill='white')
    image.save(Path(sys.argv[1]) / ('fixture.' + kind.lower()), kind)
PY
    ;;
  *) echo "usage: $0 [--fixture|--idle|--model LOCAL_DIRECTORY]" >&2; exit 2 ;;
esac
swiftc -swift-version 5 -warnings-as-errors Sources/LiveReason.swift Tests/LiveReasonChecks.swift -o "$work/check"
"$work/check" "$mode" "${2:-}"
