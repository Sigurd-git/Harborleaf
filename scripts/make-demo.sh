#!/bin/bash
# Rebuild both 4K films, localized artwork, captions and silent README previews.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"
mkdir -p .test-work/ui docs/media/en
work=$(mktemp -d "$repo/.test-work/ui/demo-XXXXXX")
renderer=(uv run --no-project --with 'playwright>=1.49,<2' --with 'numpy>=1.24,<3' --with 'Pillow>=10,<13' python)
"${renderer[@]}" scripts/demo/score.py "$work/score.wav"
for lang in zh en; do
    "${renderer[@]}" scripts/demo/capture.py scripts/demo "$work/$lang" \
        --language "$lang" --music "$work/score.wav" --gif
done
for lang in zh en; do
    dest=docs/media
    if [[ $lang == en ]]; then dest=docs/media/en; fi
    cp "$work/$lang/"{hero,connection,finder,offline,conflict,language}.png "$dest/"
    cp "$work/$lang/"harborleaf-demo.{mp4,gif,vtt} "$dest/"
done
