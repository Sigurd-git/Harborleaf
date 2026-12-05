#!/bin/bash
# Rebuild the 4K film and README artwork from the editable motion-design stage.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"
mkdir -p .test-work/ui docs/media
work=$(mktemp -d "$repo/.test-work/ui/demo-XXXXXX")
uv run --no-project --with 'playwright>=1.49,<2' python scripts/demo/capture.py scripts/demo "$work" --gif
for name in hero.png finder.png offline.png conflict.png harborleaf-demo.mp4 harborleaf-demo.gif; do
    cp "$work/$name" "docs/media/$name"
done
ls -lh docs/media
