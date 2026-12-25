#!/bin/bash
# Starts the packaged app's planner, confined, in a private home folder as the
# Live test copy uses, and checks that it stays up. With a model it finishes
# one turn. No screen, input or other app is used.
# Usage: scripts/test-planner-start.sh SIDEKICK.app [MODELS_FOLDER]
# MODELS_FOLDER holds mlx-community/... (default: SIDEKICK_TEST_MODELS, else
# this Mac's Sidekick models). Without the E2B model there it says so.
set -euo pipefail
cd "$(dirname "$0")/.."
app=$(cd "${1:?Provide the packaged app}" && pwd -P)
models=${2:-${SIDEKICK_TEST_MODELS:-"$HOME/Library/Application Support/Sidekick/Models"}}
# Short: the planner's control socket path may have 104 bytes.
home=$(mktemp -d /private/tmp/sidekick-planner.XXXXXX)
trap 'rm -rf "$home" || true' EXIT
model=mlx-community/gemma-4-e2b-it-4bit
revision=$(sed -n 's/.*"\([0-9a-f]\{40\}\)".*/\1/p' <<< "$(grep -A8 'gemmaE2B' Sources/ModelDownloadCatalog.swift)" | head -1)
target="$home/Library/Application Support/Sidekick/Models/$model"
mkdir -p "$target"
# Linked by revision, so nothing is ever made in the real folder.
if [[ -d "$models/$model/$revision" ]]; then ln -s "$models/$model/$revision" "$target/$revision"
else mkdir "$target/$revision"; fi
CFFIXED_USER_HOME="$home" "$app/Contents/MacOS/Sidekick" --test-planner -liveMLX small
