#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p dist/Preview
swiftc -swift-version 5 Sources/CompanionArt.swift Sources/MenuIcon.swift scripts/MenuPreview.swift -o "$work/render"
"$work/render" "$work"
for mode in light dark; do
  ffmpeg -loglevel error -y -framerate 16 -i "$work/$mode-%02d.png" \
    -filter_complex 'split[x][y];[x]palettegen=stats_mode=full[p];[y][p]paletteuse=dither=bayer:bayer_scale=4' \
    -loop 0 "dist/Preview/Menu-$mode.gif"
done
ffmpeg -loglevel error -y -framerate 16 -i "$work/light-%02d.png" -framerate 16 -i "$work/dark-%02d.png" \
  -filter_complex '[0:v][1:v]concat=n=2:v=1:a=0,format=yuv420p' -c:v libx264 -crf 13 -movflags +faststart dist/Preview/Menu.mp4
