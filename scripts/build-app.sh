#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
arch="${CLOUDMOUNT_ARCH:-$(uname -m)}"
vendor_arch="$arch"
[[ "$arch" == "x86_64" ]] && vendor_arch=amd64
bash scripts/fetch-engine.sh "$vendor_arch"
cloudmount_uv="${CLOUDMOUNT_UV:-$HOME/.local/bin/uv}"
"$cloudmount_uv" run python scripts/release-manifest.py --capture-inputs dist/build-inputs.json
go_binary="${CLOUDMOUNT_GO:-/opt/homebrew/bin/go}"
[[ -x "$go_binary" ]] || go_binary=$(command -v go)
go_arch=arm64
[[ "$arch" == "x86_64" ]] && go_arch=amd64
mkdir -p Engine/bin
(
  cd Engine
  CGO_ENABLED=1 GOOS=darwin GOARCH="$go_arch" "$go_binary" build -trimpath -o bin/cloudmount-service ./cmd/cloudmount-service
)
/usr/bin/swift build -c release --arch "$arch"
binary_dir=$(/usr/bin/swift build -c release --arch "$arch" --show-bin-path)
app="$PWD/dist/CloudMount.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary_dir/CloudMount" "$app/Contents/MacOS/CloudMount"
cp "$binary_dir/cloudmountctl" "$app/Contents/MacOS/cloudmountctl"
cp "Vendor/rclone/$vendor_arch/rclone" "$app/Contents/Resources/rclone"
cp Engine/bin/cloudmount-service "$app/Contents/Resources/cloudmount-service"
cp Vendor/rclone/LICENSE "$app/Contents/Resources/RCLONE-LICENSE.txt"
cp Vendor/rclone/manifest.json "$app/Contents/Resources/engine-manifest.json"
if [[ -d Vendor/licenses ]]; then
  /usr/bin/ditto Vendor/licenses "$app/Contents/Resources/ThirdPartyLicenses"
fi
/usr/bin/swift scripts/make-icon.swift "$PWD/dist/AppIcon.iconset"
/usr/bin/iconutil -c icns "$PWD/dist/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CloudMount</string>
<key>CFBundleIdentifier</key><string>com.sigurd.cloudmount</string>
<key>CFBundleName</key><string>CloudMount</string>
<key>CFBundleDisplayName</key><string>CloudMount</string>
<key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
<key>CFBundleLocalizations</key><array><string>zh-Hans</string></array>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2.12</string>
<key>CFBundleVersion</key><string>18</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSSupportsAutomaticGraphicsSwitching</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
identity="${CLOUDMOUNT_SIGN_IDENTITY:--}"
/usr/bin/codesign --force --sign "$identity" --identifier com.sigurd.cloudmount.engine "$app/Contents/Resources/rclone"
/usr/bin/codesign --force --sign "$identity" --identifier com.sigurd.cloudmount.offline-service "$app/Contents/Resources/cloudmount-service"
/usr/bin/codesign --force --sign "$identity" --identifier com.sigurd.cloudmount.ctl "$app/Contents/MacOS/cloudmountctl"
/usr/bin/codesign --force --sign "$identity" "$app"
bash scripts/build-finder.sh "$app" "$identity"
/usr/bin/codesign --verify --deep --strict "$app"
"$cloudmount_uv" run python scripts/release-manifest.py "$app" dist/build-manifest.json --inputs dist/build-inputs.json
echo "Built and verified: $app"
if [[ "${1:-}" == "--install" ]]; then
  if /usr/bin/pgrep -f '^/Applications/CloudMount.app/Contents/MacOS/CloudMount([[:space:]]|$)' >/dev/null; then
    echo 'CloudMount is running. Safely eject its volumes and quit before installation; the built app remains in dist/.' >&2
    exit 2
  fi
  if [[ -e /Applications/CloudMount.app ]]; then
    /usr/bin/ditto /Applications/CloudMount.app "dist/CloudMount-backup-$(date +%Y%m%d-%H%M%S).app"
  fi
  /usr/bin/ditto "$app" /Applications/CloudMount.app
  /usr/bin/codesign --verify --deep --strict /Applications/CloudMount.app
  echo "Installed: /Applications/CloudMount.app"
fi
