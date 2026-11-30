#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
repo="$PWD"
[[ $# -eq 0 || ( $# -eq 1 && "$1" == --install ) ]] || { echo "Usage: $0 [--install]" >&2; exit 2; }
arch="${CLOUDMOUNT_ARCH:-$(uname -m)}"
case "$arch" in
  arm64) go_arch=arm64 ;;
  x86_64) go_arch=amd64 ;;
  *) echo "Unsupported architecture: $arch" >&2; exit 2 ;;
esac
output="${CLOUDMOUNT_OUTPUT_DIR:-$repo/dist}"
mkdir -p "$output"
output=$(cd "$output" && pwd -P)
lock="$output/.cloudmount-release.lock"
mkdir "$lock" || { echo "Build or packaging already in progress in $output" >&2; exit 2; }
install_stage=""
cleanup() {
  rm -rf "$lock"
  if [[ -n "$install_stage" && ! -e "$install_stage/Previous.app" ]]; then
    rm -rf "$install_stage"
  fi
}
trap cleanup EXIT
stage="$lock/build"
mkdir "$stage"

cloudmount_uv="${CLOUDMOUNT_UV:-$(command -v uv || true)}"
cloudmount_uv="${cloudmount_uv:-$HOME/.local/bin/uv}"
go_binary="${CLOUDMOUNT_GO:-$(command -v go || true)}"
go_binary="${go_binary:-/opt/homebrew/bin/go}"
version=$(/usr/bin/plutil -extract version raw release.json)
build=$(/usr/bin/plutil -extract build raw release.json)
minimum=$(/usr/bin/plutil -extract minimum_macos raw release.json)
go_toolchain=$(/usr/bin/plutil -extract go_toolchain raw release.json)
rclone_version=$(/usr/bin/plutil -extract version raw Vendor/rclone/manifest.json)
[[ $(cat Engine/third_party/rclone/VERSION) == "v$rclone_version" ]] || {
  echo "Vendored rclone version differs from Vendor/rclone/manifest.json." >&2
  exit 2
}
"$cloudmount_uv" run --locked python scripts/release-manifest.py --capture-inputs "$stage/build-inputs.json"

# Explicit C and linker targets prevent a new SDK from setting the deployment minimum.
export MACOSX_DEPLOYMENT_TARGET="$minimum"
export CGO_ENABLED=1 GOOS=darwin GOARCH="$go_arch" GOTOOLCHAIN="$go_toolchain"
export CC=/usr/bin/clang CGO_CFLAGS="-mmacosx-version-min=$minimum"
export CGO_LDFLAGS="-mmacosx-version-min=$minimum"
(
  cd Engine
  "$go_binary" build -mod=readonly -trimpath -buildvcs=false -o "$stage/cloudmount-service" ./cmd/cloudmount-service
  cd third_party/rclone
  # CloudMount uses serve nfs. The optional cmount build tag requires macFUSE headers.
  "$go_binary" build -mod=readonly -trimpath -buildvcs=false \
    -ldflags "-linkmode=external -s -w -X github.com/rclone/rclone/fs.Version=v$rclone_version" \
    -o "$stage/rclone" .
)

swift_build=(/usr/bin/swift build --scratch-path "$output/.swift-build" -c release --arch "$arch")
"${swift_build[@]}" --product CloudMount
"${swift_build[@]}" --product cloudmountctl
binary_dir=$("${swift_build[@]}" --show-bin-path)
app="$stage/CloudMount.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary_dir/CloudMount" "$binary_dir/cloudmountctl" "$app/Contents/MacOS/"
cp "$stage/rclone" "$stage/cloudmount-service" "$app/Contents/Resources/"
cp Vendor/rclone/LICENSE "$app/Contents/Resources/RCLONE-LICENSE.txt"
cat > "$app/Contents/Resources/engine-manifest.json" <<ENGINE
{
  "version": "$rclone_version",
  "source": "Engine/third_party/rclone",
  "toolchain": "$go_toolchain",
  "build_tags": []
}
ENGINE
cp release.json "$app/Contents/Resources/release.json"
cp docs/troubleshooting.md "$app/Contents/Resources/troubleshooting.md"
/usr/bin/ditto Vendor/licenses "$app/Contents/Resources/ThirdPartyLicenses"
"$cloudmount_uv" run --locked python scripts/release-manifest.py --prepare-licenses "$app" \
  --go-binary "$go_binary"
/usr/bin/swift scripts/make-icon.swift "$stage/AppIcon.iconset"
/usr/bin/iconutil -c icns "$stage/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<PLIST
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
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$build</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>$minimum</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSSupportsAutomaticGraphicsSwitching</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST

identity="${CLOUDMOUNT_SIGN_IDENTITY:--}"
sign_flags=()
app_entitlements=()
if [[ "$identity" != "-" ]]; then
  sign_flags=(--timestamp --options runtime)
  # Developer ID builds claim the App Group through the team-scoped profile.
  : "${CLOUDMOUNT_APP_PROVISIONING_PROFILE:?Developer ID signing needs the app provisioning profile.}"
  bash scripts/team-entitlements.sh entitlements/CloudMountFinderHost.entitlements \
    "$CLOUDMOUNT_APP_PROVISIONING_PROFILE" com.sigurd.cloudmount "$stage/CloudMount.entitlements"
  app_entitlements=(--entitlements "$stage/CloudMount.entitlements")
fi
if [[ -n "${CLOUDMOUNT_APP_PROVISIONING_PROFILE:-}" ]]; then
  cp "$CLOUDMOUNT_APP_PROVISIONING_PROFILE" "$app/Contents/embedded.provisionprofile"
fi
/usr/bin/codesign --force --sign "$identity" ${sign_flags[@]+"${sign_flags[@]}"} --identifier com.sigurd.cloudmount.engine "$app/Contents/Resources/rclone"
/usr/bin/codesign --force --sign "$identity" ${sign_flags[@]+"${sign_flags[@]}"} --identifier com.sigurd.cloudmount.offline-service "$app/Contents/Resources/cloudmount-service"
/usr/bin/codesign --force --sign "$identity" ${sign_flags[@]+"${sign_flags[@]}"} --identifier com.sigurd.cloudmount.ctl "$app/Contents/MacOS/cloudmountctl"
/usr/bin/codesign --force --sign "$identity" ${sign_flags[@]+"${sign_flags[@]}"} \
  ${app_entitlements[@]+"${app_entitlements[@]}"} "$app"
CLOUDMOUNT_ARCH="$arch" bash scripts/build-finder.sh "$app" "$identity"
/usr/bin/codesign --verify --deep --strict "$app"
"$cloudmount_uv" run --locked python scripts/release-manifest.py "$app" "$stage/build-manifest.json" \
  --inputs "$stage/build-inputs.json" --go-binary "$go_binary"

if [[ -e "$output/CloudMount.app" ]]; then
  mv "$output/CloudMount.app" "$stage/Previous.app"
fi
if ! mv "$app" "$output/CloudMount.app"; then
  if [[ -e "$stage/Previous.app" ]]; then
    mv "$stage/Previous.app" "$output/CloudMount.app"
  fi
  exit 1
fi
mv "$stage/build-manifest.json" "$output/build-manifest.json"
app="$output/CloudMount.app"
echo "Built and verified: $app"
if [[ "${1:-}" == "--install" ]]; then
  if /usr/bin/pgrep -f '^/Applications/CloudMount.app/Contents/MacOS/CloudMount([[:space:]]|$)' >/dev/null; then
    echo "CloudMount is running. Safely eject its volumes and quit before installation. The built app remains in $output." >&2
    exit 2
  fi
  installed="/Applications/CloudMount.app"
  install_stage=$(mktemp -d /Applications/.cloudmount-install.XXXXXX)
  /usr/bin/ditto "$app" "$install_stage/CloudMount.app"
  /usr/bin/codesign --verify --deep --strict "$install_stage/CloudMount.app"
  if [[ -e "$installed" ]]; then
    /usr/bin/ditto "$installed" "$output/CloudMount-backup-$(date +%Y%m%d-%H%M%S).app"
    mv "$installed" "$install_stage/Previous.app"
  fi
  if ! mv "$install_stage/CloudMount.app" "$installed"; then
    if [[ -e "$install_stage/Previous.app" ]]; then
      mv "$install_stage/Previous.app" "$installed"
    fi
    exit 1
  fi
  rm -rf "$install_stage"
  install_stage=""
  echo "Installed: $installed"
fi
