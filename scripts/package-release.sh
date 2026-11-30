#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
repo="$PWD"
mode=local
if [[ $# -eq 1 && "$1" == --notarize ]]; then
  mode=distribution
elif [[ $# -eq 1 && "$1" == --preflight ]]; then
  # Every distribution check that runs locally, stopping before anything is sent to Apple.
  mode=preflight
elif [[ $# -ne 0 ]]; then
  echo "Usage: $0 [--notarize | --preflight]" >&2
  exit 2
fi
output="${CLOUDMOUNT_OUTPUT_DIR:-$repo/dist}"
output=$(cd "$output" && pwd -P)
app="$output/CloudMount.app"
manifest="$output/build-manifest.json"
[[ -d "$app" && -f "$manifest" ]] || { echo 'Run scripts/build-app.sh first.' >&2; exit 2; }
lock="$output/.cloudmount-release.lock"
mkdir "$lock" || { echo "Build or packaging already in progress in $output" >&2; exit 2; }
mount_path="$lock/mounted"
mounted=0
cleanup() {
  if [[ $mounted == 1 ]]; then
    /usr/bin/hdiutil detach "$mount_path" || {
      echo "Could not detach $mount_path. Clean up the temporary release directory after unmounting." >&2
      return
    }
  fi
  rm -rf "$lock"
}
trap cleanup EXIT
cloudmount_uv="${CLOUDMOUNT_UV:-$(command -v uv || true)}"
cloudmount_uv="${cloudmount_uv:-$HOME/.local/bin/uv}"
flags=()
if [[ "$mode" != local ]]; then
  flags=(--distribution)
  : "${CLOUDMOUNT_SIGN_IDENTITY:?Set the Developer ID Application signing identity.}"
  if [[ "$mode" == distribution ]]; then
    : "${CLOUDMOUNT_NOTARY_PROFILE:?Set the Apple notary Keychain profile name.}"
  fi
  [[ "$CLOUDMOUNT_SIGN_IDENTITY" != "-" ]] || { echo "Developer ID signing is required." >&2; exit 2; }
fi
/usr/bin/codesign --verify --deep --strict "$app"
"$cloudmount_uv" run --locked python scripts/release-manifest.py "$app" "$manifest" \
  --verify ${flags[@]+"${flags[@]}"}
version=$(/usr/bin/plutil -extract version raw release.json)
build=$(/usr/bin/plutil -extract build raw release.json)
minimum=$(/usr/bin/plutil -extract minimum_macos raw release.json)
arch=$(/usr/bin/plutil -extract architecture raw "$manifest")
sheru_app=$(/usr/bin/plutil -extract sheru.app_version raw release.json)
sheru_bridge=$(/usr/bin/plutil -extract sheru.bridge_version raw release.json)
base="CloudMount-$version-$arch"
if [[ "$mode" == local ]]; then
  base="$base-local"
  provenance="此包用于本机试用，发行签名及公证状态见正式 Release。"
else
  provenance="此包使用 Developer ID 签名并通过 Apple 公证。"
fi

stage="$lock/package"
mkdir -p "$stage/Documentation/docs"
/usr/bin/ditto "$app" "$stage/CloudMount.app"
ln -s /Applications "$stage/Applications"
cp README.md CHANGELOG.md "$stage/Documentation/"
cp docs/guide.md docs/troubleshooting.md "$stage/Documentation/docs/"
cp "$manifest" "$stage/Documentation/build-manifest.json"
cat > "$stage/安装与迁移.md" <<INSTRUCTIONS
# CloudMount $version 安装与迁移

构建 ${build}，${arch}。二进制部署目标为 macOS ${minimum}。实际测试范围见更新日志。

$provenance

先安全推出旧连接并退出应用，保留旧版与连接的数据备份，再把 CloudMount.app 拖入「应用程序」。

[首次使用与迁移](Documentation/docs/guide.md) · [按提示排错](Documentation/docs/troubleshooting.md) · [更新日志](Documentation/CHANGELOG.md)

Finder 可独立使用。Sheru 连接器与可选桥接请参阅 [Sheru 指南](https://github.com/Sigurd-git/cloudmount/blob/main/integrations/sheru/README.md)。原生桥接 ${sheru_bridge} 对应官方 Apple Silicon Sheru ${sheru_app}。
INSTRUCTIONS

notarize() {
  local archive="$1" report="$2"
  if ! /usr/bin/xcrun notarytool submit "$archive" --keychain-profile "$CLOUDMOUNT_NOTARY_PROFILE" \
    --wait --output-format json > "$report"; then
    echo "Apple notarization could not complete for $(basename "$archive")." >&2
    return 1
  fi
  local status id
  status=$(/usr/bin/plutil -extract status raw "$report")
  id=$(/usr/bin/plutil -extract id raw "$report")
  printf '%s %s %s\n' "$(basename "$archive")" "$status" "$id" >> "$lock/notarization.txt"
  if [[ "$status" != Accepted ]]; then
    cp "$lock/notarization.txt" "$output/$base-notarization-failed.txt"
    echo "Apple did not accept $(basename "$archive"). Check the recorded submission with notarytool log." >&2
    return 1
  fi
}
if [[ "$mode" == preflight ]]; then
  /usr/bin/syspolicy_check notary-submission "$stage/CloudMount.app"
  echo "Preflight passed: Developer ID signature, entitlements, provisioning profiles and notarization requirements. Nothing was sent to Apple."
  exit 0
fi
if [[ "$mode" == distribution ]]; then
  /usr/bin/syspolicy_check notary-submission "$stage/CloudMount.app"
  /usr/bin/ditto -c -k --keepParent "$stage/CloudMount.app" "$lock/for-notary.zip"
  notarize "$lock/for-notary.zip" "$lock/app-notary.json"
  /usr/bin/xcrun stapler staple "$stage/CloudMount.app"
  /usr/bin/xcrun stapler validate "$stage/CloudMount.app"
fi

dmg="$lock/$base.dmg"
zip="$lock/$base.zip"
/usr/bin/hdiutil create -volname "CloudMount $version" -srcfolder "$stage" -format UDZO "$dmg"
/usr/bin/ditto -c -k --sequesterRsrc "$stage" "$zip"
"$cloudmount_uv" run --locked python scripts/normalize-zip-utf8.py "$zip"
if [[ "$mode" == distribution ]]; then
  /usr/bin/codesign --sign "$CLOUDMOUNT_SIGN_IDENTITY" --timestamp "$dmg"
  /usr/bin/codesign --verify --strict "$dmg"
  notarize "$dmg" "$lock/dmg-notary.json"
  /usr/bin/xcrun stapler staple "$dmg"
  /usr/bin/xcrun stapler validate "$dmg"
  /usr/sbin/spctl --assess --type open --context context:primary-signature "$dmg"
fi

verify_payload() {
  local directory="$1" unpacked="$1/CloudMount.app"
  /usr/bin/codesign --verify --deep --strict "$unpacked"
  "$cloudmount_uv" run --locked python scripts/release-manifest.py "$unpacked" "$manifest" \
    --verify-copy ${flags[@]+"${flags[@]}"}
  "$cloudmount_uv" run --locked python scripts/verify-release-artifacts.py "$directory" "$manifest"
  if [[ "$mode" == distribution ]]; then
    /usr/bin/xcrun stapler validate "$unpacked"
    /usr/bin/syspolicy_check distribution "$unpacked"
  fi
}
mkdir "$lock/unpacked" "$mount_path"
/usr/bin/ditto -x -k "$zip" "$lock/unpacked"
verify_payload "$lock/unpacked"
/usr/bin/hdiutil verify "$dmg"
/usr/bin/hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount_path" "$dmg"
mounted=1
verify_payload "$mount_path"
/usr/bin/hdiutil detach "$mount_path"
mounted=0

(
  cd "$lock"
  /usr/bin/shasum -a 256 "$base.dmg" "$base.zip" > SHA256SUMS.txt
  /usr/bin/shasum -a 256 -c SHA256SUMS.txt
)
mv "$dmg" "$zip" "$lock/SHA256SUMS.txt" "$output/"
if [[ "$mode" == distribution ]]; then
  mv "$lock/notarization.txt" "$output/$base-notarization.txt"
fi
echo "Packaged and verified: $output/$base.{dmg,zip}"
