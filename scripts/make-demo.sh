#!/bin/bash
# Rebuilds the README images and the demo video in docs/media/ from the current UI.
#
# 1. Draws the app's screens from fixture state (scripts/render-ui-previews.sh:
#    debug build, isolated validation bundle, no server, no mount, no user data).
# 2. Exports the Finder extension's badge images and macOS file icons.
# 3. Lays them out on scripts/demo/stage.html and captures stills and video
#    frames with the installed Google Chrome, then encodes with ffmpeg.
#
# Needs Xcode/Swift, uv, ffmpeg and Google Chrome. Takes a few minutes.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"
work="$repo/.test-work/ui/demo-$(date +%Y%m%d-%H%M%S)"
stage="$work/stage"
media="$repo/docs/media"
mkdir -p "$stage/ui" "$stage/assets" "$media" .build/demo

bash scripts/render-ui-previews.sh "$work"
cp "$work"/out/*.png "$stage/ui/"

/usr/bin/swiftc -O -parse-as-library -o .build/demo/export-assets scripts/demo/export-assets.swift \
  Sources/HarborleafFinder/BadgeImages.swift Sources/HarborleafFinder/FinderSnapshot.swift
.build/demo/export-assets "$stage/assets"
/usr/bin/swift scripts/make-icon.swift "$stage/assets/appicon"
cp scripts/demo/stage.html "$stage/"

uv run --no-project --with 'playwright>=1.49,<2' python scripts/demo/capture.py "$stage" "$work/capture"

# Stills: README images.
for name in hero finder offline conflict; do cp "$work/capture/$name.png" "$media/$name.png"; done
cp "$work/capture/harborleaf-demo.mp4" "$media/harborleaf-demo.mp4"

# Animated preview for the README (GitHub does not embed repository videos):
# the Finder, offline and upload part of the video, smaller and slower.
ffmpeg -hide_banner -loglevel error -y -ss 10.4 -to 37.8 -i "$media/harborleaf-demo.mp4" \
  -vf "fps=12,scale=960:-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=160:stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle" \
  "$media/harborleaf-demo.gif"

ls -lh "$media"
