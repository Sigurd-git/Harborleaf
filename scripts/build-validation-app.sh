#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
work="${1:?Usage: build-validation-app.sh ABSOLUTE_WORK_UNDER_.test-work/ui/}"
case "$work" in "$repo/.test-work/ui/"*) ;; *) echo 'Use an isolated .test-work/ui directory' >&2; exit 2;; esac
cd "$repo"
/usr/bin/swift build --product Harborleaf
binary_dir=$(/usr/bin/swift build --show-bin-path)
app="$repo/.build/ui-validation/HarborleafValidation.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$work/app" "$work/mounts"
cp "$binary_dir/Harborleaf" "$app/Contents/MacOS/Harborleaf"
cp Engine/bin/harborleaf-service "$app/Contents/Resources/harborleaf-service"
arch=arm64
[[ $(uname -m) == x86_64 ]] && arch=amd64
cp "Vendor/rclone/$arch/rclone" "$app/Contents/Resources/rclone"
harborleaf_uv="${HARBORLEAF_UV:-$HOME/.local/bin/uv}"
"$harborleaf_uv" run python -c 'import json,pathlib,sys;w=pathlib.Path(sys.argv[1]);p=pathlib.Path(sys.argv[2]);p.write_text(json.dumps({"root":str(w/"app"),"mounts":str(w/"mounts")}))' "$work" "$app/Contents/Resources/validation-paths.json"
bash scripts/install-app-art.sh "$app/Contents/Resources" "$work/AppIcon.iconset"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Harborleaf</string>
<key>CFBundleIdentifier</key><string>com.sigurd.harborleaf.validation</string>
<key>CFBundleName</key><string>Harborleaf Validation</string>
<key>CFBundleDisplayName</key><string>Harborleaf Validation</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>0.2.1</string>
<key>CFBundleVersion</key><string>4</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign - --identifier com.sigurd.harborleaf.validation.offline-service "$app/Contents/Resources/harborleaf-service"
/usr/bin/codesign --force --sign - --identifier com.sigurd.harborleaf.validation.engine "$app/Contents/Resources/rclone"
/usr/bin/codesign --force --sign - "$app"
bash scripts/build-finder.sh "$app" -
echo "Built isolated debug UI acceptance bundle: $app"
