#!/bin/bash
# Draws the recovery, conflict and settings screens from fixture state into PNG
# files for review. Uses a debug build inside an isolated validation bundle: no
# server, no mount, and no access to the user's own Harborleaf data.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
work="${1:?Usage: render-ui-previews.sh ABSOLUTE_WORK_UNDER_.test-work/ui/}"
shift
case "$work" in "$repo/.test-work/ui/"*) ;; *) echo 'Use an isolated .test-work/ui directory' >&2; exit 2;; esac
cd "$repo"
/usr/bin/swift build --product Harborleaf
binary_dir=$(/usr/bin/swift build --show-bin-path)
app="$repo/.build/ui-render/HarborleafRender.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$work/app" "$work/mounts" "$work/out"
cp "$binary_dir/Harborleaf" "$app/Contents/MacOS/Harborleaf"
/usr/bin/python3 -c 'import json,sys;open(sys.argv[2],"w").write(json.dumps({"root":sys.argv[1]+"/app","mounts":sys.argv[1]+"/mounts"}))' \
  "$work" "$app/Contents/Resources/validation-paths.json"
bash scripts/install-app-art.sh "$app/Contents/Resources" "$work/AppIcon.iconset"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Harborleaf</string>
<key>CFBundleIdentifier</key><string>com.sigurd.harborleaf.validation</string>
<key>CFBundleName</key><string>Harborleaf Validation</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>0.0.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign - "$app" >/dev/null
# A clean environment keeps the settings screen's sign-in check independent of the calling shell.
/usr/bin/env -i HOME="$HOME" USER="$USER" PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
  "$app/Contents/MacOS/Harborleaf" --render-ui "$work/out" "$@"
