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
output="${HARBORLEAF_OUTPUT_DIR:-$repo/dist}"
output=$(cd "$output" && pwd -P)
app="$output/Harborleaf.app"
manifest="$output/build-manifest.json"
[[ -d "$app" && -f "$manifest" ]] || { echo 'Run scripts/build-app.sh first.' >&2; exit 2; }
lock="$output/.harborleaf-release.lock"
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
harborleaf_uv="${HARBORLEAF_UV:-$(command -v uv || true)}"
harborleaf_uv="${harborleaf_uv:-$HOME/.local/bin/uv}"
flags=()
if [[ "$mode" != local ]]; then
  flags=(--distribution)
  : "${HARBORLEAF_SIGN_IDENTITY:?Set the Developer ID Application signing identity.}"
  if [[ "$mode" == distribution ]]; then
    : "${HARBORLEAF_NOTARY_PROFILE:?Set the Apple notary Keychain profile name.}"
  fi
  [[ "$HARBORLEAF_SIGN_IDENTITY" != "-" ]] || { echo "Developer ID signing is required." >&2; exit 2; }
fi
/usr/bin/codesign --verify --deep --strict "$app"
"$harborleaf_uv" run --locked python scripts/release-manifest.py "$app" "$manifest" \
  --verify ${flags[@]+"${flags[@]}"}
version=$(/usr/bin/plutil -extract version raw "$manifest")
build=$(/usr/bin/plutil -extract build raw "$manifest")
minimum=$(/usr/bin/plutil -extract minimum_macos raw "$manifest")
arch=$(/usr/bin/plutil -extract architecture raw "$manifest")
base="Harborleaf-$version-$arch"
if [[ "$mode" == local ]]; then
  base="$base-local"
  provenance="此包用于本机试用，发行签名及公证状态见正式 Release。"
  provenance_en="This preview uses ad hoc signing and has not been notarized by Apple."
else
  provenance="此包使用 Developer ID 签名并通过 Apple 公证。"
  provenance_en="This package is signed with Developer ID and notarized by Apple."
fi
if [[ -n "${HARBORLEAF_DEV_BUILD:-}" ]]; then
  base="Harborleaf-$version-$arch-dev-$build"
fi

release_url=https://github.com/Sigurd-git/Harborleaf/releases
sparkle=""
if [[ -z "${HARBORLEAF_DEV_BUILD:-}" && -n "${HARBORLEAF_UPDATE_KEY_ACCOUNT:-}${HARBORLEAF_UPDATE_PUBLIC_KEY:-}" ]] &&
  update_key=$(/usr/bin/plutil -extract SUPublicEDKey raw "$app/Contents/Info.plist" 2>/dev/null); then
  signature_kind=$(/usr/bin/plutil -extract signature.kind raw "$manifest")
  # An update from a Developer ID build is only distributed after notarization.
  if [[ "$mode" != local || "$signature_kind" == adhoc ]]; then
    sparkle="$lock/sparkle"
    bash scripts/fetch-sparkle.sh "$sparkle"
    default_account=harborleaf-updates
    if [[ "$signature_kind" == adhoc ]]; then
      default_account=harborleaf-preview-updates
    fi
    update_account="${HARBORLEAF_UPDATE_KEY_ACCOUNT:-$default_account}"
    if ! signing_key=$("$sparkle/bin/generate_keys" --account "$update_account" -p) ||
      [[ "$signing_key" != "$update_key" ]]; then
      echo "The Sparkle Keychain account must match SUPublicEDKey in the built app." >&2
      exit 2
    fi
  fi
fi

stage="$lock/package"
mkdir -p "$stage/Documentation/docs"
/usr/bin/ditto "$app" "$stage/Harborleaf.app"
ln -s /Applications "$stage/Applications"
"$harborleaf_uv" run --locked python scripts/verify-release-artifacts.py "$stage" "$manifest" --stage-docs
cat > "$stage/安装与迁移.md" <<INSTRUCTIONS
# Harborleaf $version 安装与迁移

构建 ${build}，${arch}。二进制部署目标为 macOS ${minimum}。实际测试范围见更新日志。

$provenance

从更名前的版本迁移时，先在旧应用里同步或导出未上传的修改，断开所有连接并退出，备份配置和数据，再把 Harborleaf.app 拖入「应用程序」。首次打开后需要重新建立连接。Finder 徽标和右键菜单只在支持 Finder 集成的构建中可用。详细步骤见[从旧版更新](Documentation/docs/guide.md#update)。

[首次使用与迁移](Documentation/docs/guide.md) · [按提示排错](Documentation/docs/troubleshooting.md) · [更新日志](Documentation/CHANGELOG.md) · [English](<Install and Upgrade.md>)

INSTRUCTIONS
cat > "$stage/Install and Upgrade.md" <<INSTRUCTIONS
# Harborleaf $version Installation and Upgrades

Build $build for $arch. Minimum deployment target is macOS $minimum. See the changelog for the versions tested.

$provenance_en

Drag Harborleaf.app to Applications. Open **Harborleaf → Settings → 通用 (General) → 语言 (Language)** and choose **English**.

Before upgrading, finish pending uploads or export them, disconnect all connections, and quit. If you are moving from the app's old name, back up its data first and recreate your connections in Harborleaf. Finder badges and context menus are available only in builds that support Finder integration.

[User Guide](Documentation/docs/guide.en.md) · [Troubleshooting](Documentation/docs/troubleshooting.en.md) · [Changelog](Documentation/CHANGELOG.md) · [简体中文](安装与迁移.md)

INSTRUCTIONS

notarize() {
  local archive="$1" report="$2"
  if ! /usr/bin/xcrun notarytool submit "$archive" --keychain-profile "$HARBORLEAF_NOTARY_PROFILE" \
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
  /usr/bin/syspolicy_check notary-submission "$stage/Harborleaf.app"
  echo "Preflight passed: Developer ID signature, entitlements, provisioning profiles and notarization requirements. Nothing was sent to Apple."
  exit 0
fi
if [[ "$mode" == distribution ]]; then
  /usr/bin/syspolicy_check notary-submission "$stage/Harborleaf.app"
  /usr/bin/ditto -c -k --keepParent "$stage/Harborleaf.app" "$lock/for-notary.zip"
  notarize "$lock/for-notary.zip" "$lock/app-notary.json"
  /usr/bin/xcrun stapler staple "$stage/Harborleaf.app"
  /usr/bin/xcrun stapler validate "$stage/Harborleaf.app"
fi

dmg="$lock/$base.dmg"
zip="$lock/$base.zip"
/usr/bin/hdiutil create -volname "Harborleaf $version" -srcfolder "$stage" -format UDZO "$dmg"
/usr/bin/ditto -c -k --sequesterRsrc "$stage" "$zip"
"$harborleaf_uv" run --locked python scripts/normalize-zip-utf8.py "$zip"
if [[ "$mode" == distribution ]]; then
  /usr/bin/codesign --sign "$HARBORLEAF_SIGN_IDENTITY" --timestamp "$dmg"
  /usr/bin/codesign --verify --strict "$dmg"
  notarize "$dmg" "$lock/dmg-notary.json"
  /usr/bin/xcrun stapler staple "$dmg"
  /usr/bin/xcrun stapler validate "$dmg"
  /usr/sbin/spctl --assess --type open --context context:primary-signature "$dmg"
fi

verify_app() {
  local unpacked="$1"
  /usr/bin/codesign --verify --deep --strict "$unpacked"
  "$harborleaf_uv" run --locked python scripts/release-manifest.py "$unpacked" "$manifest" \
    --verify-copy ${flags[@]+"${flags[@]}"}
  if [[ "$mode" == distribution ]]; then
    /usr/bin/xcrun stapler validate "$unpacked"
    /usr/bin/syspolicy_check distribution "$unpacked"
  fi
}
verify_payload() {
  verify_app "$1/Harborleaf.app"
  "$harborleaf_uv" run --locked python scripts/verify-release-artifacts.py "$1" "$manifest"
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

if [[ -n "$sparkle" ]]; then
  updates="$lock/$base-updates"
  update_zip="$updates/$base-update.zip"
  mkdir "$updates" "$lock/unpacked-update"
  /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$stage/Harborleaf.app" "$update_zip"
  /usr/bin/ditto -x -k "$update_zip" "$lock/unpacked-update"
  verify_app "$lock/unpacked-update/Harborleaf.app"
  "$sparkle/bin/generate_appcast" --account "$update_account" --maximum-deltas 0 \
    --download-url-prefix "$release_url/download/v$version/" --link "$release_url/tag/v$version" "$updates"
  "$sparkle/bin/sign_update" --account "$update_account" --verify "$updates/appcast.xml"
fi

(
  cd "$lock"
  /usr/bin/shasum -a 256 "$base.dmg" "$base.zip" > SHA256SUMS.txt
  /usr/bin/shasum -a 256 -c SHA256SUMS.txt
)
mv "$dmg" "$zip" "$lock/SHA256SUMS.txt" "$output/"
if [[ "$mode" == distribution ]]; then
  mv "$lock/notarization.txt" "$output/$base-notarization.txt"
fi
if [[ -n "$sparkle" ]]; then
  mkdir -p "$output/$base-updates"
  mv "$update_zip" "$updates/appcast.xml" "$output/$base-updates/"
  echo "Prepared signed in-app update: $output/$base-updates"
fi
echo "Packaged and verified: $output/$base.{dmg,zip}"
