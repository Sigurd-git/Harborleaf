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
ffmpeg -hide_banner -loglevel error -y -i "$work/en/harborleaf-demo.mp4" \
    -map 0:a:0 -c:a copy -map_metadata -1 -metadata title="Tide Canon" \
    -metadata artist="Harborleaf" -metadata comment="Original composition and recording, CC0 1.0 Universal" \
    -metadata:s:a:0 language=zxx -movflags +faststart "$work/tide-canon.m4a"
cp "$work/tide-canon.m4a" docs/media/
