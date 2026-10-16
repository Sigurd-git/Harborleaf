#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/dist/CloudMount.app"
[[ -d "$app" ]] || { echo 'Run scripts/build-app.sh first' >&2; exit 2; }
/usr/bin/codesign --verify --deep --strict "$app"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
[[ "$version" == '0.2.13' ]] || { echo 'Build CloudMount 0.2.13 before packaging' >&2; exit 2; }
arch=$(/usr/bin/lipo -archs "$app/Contents/MacOS/CloudMount")
[[ "$arch" == 'arm64' || "$arch" == 'x86_64' ]] || { echo 'Expected one supported architecture' >&2; exit 2; }
for executable in MacOS/cloudmountctl Resources/cloudmount-service Resources/rclone PlugIns/CloudMountFinder.appex/Contents/MacOS/CloudMountFinder; do
  [[ -x "$app/Contents/$executable" ]] || { echo "Missing executable: $executable" >&2; exit 2; }
  [[ $(/usr/bin/lipo -archs "$app/Contents/$executable") == "$arch" ]] || { echo "Architecture mismatch: $executable" >&2; exit 2; }
done
cloudmount_uv="${CLOUDMOUNT_UV:-$HOME/.local/bin/uv}"
[[ -f dist/build-manifest.json ]] || { echo 'Missing build-time manifest; rebuild the app' >&2; exit 2; }
"$cloudmount_uv" run python scripts/release-manifest.py "$app" dist/build-manifest.json --verify
stage=$(mktemp -d "$PWD/dist/package-stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
/usr/bin/ditto "$app" "$stage/CloudMount.app"
ln -s /Applications "$stage/Applications"
mkdir -p "$stage/Documentation/docs" "$stage/Documentation/Engine/internal/remote" "$stage/Documentation/Engine/third_party/rclone"
for document in README.md docs/file-operations-0.2.13.md docs/finder-actions-0.2.12.md docs/finder-behavior-0.2.11.md docs/unmount-0.2.10.md docs/thumbnails-0.2.9.md docs/local-open-0.2.8.md docs/usability-0.2.7.md docs/optimization-0.2.6.md docs/sheru-badges-0.2.5.md docs/migration-0.2.md docs/third-party-licenses.md docs/sheru-native-0.2.3.md docs/permanent-delete-0.2.1.md docs/finder-optimization-0.2.1.md docs/optimization-0.2.2.md docs/validation-0.2.md; do
  [[ -f "$document" ]] || { echo "Missing release document: $document" >&2; exit 2; }
  cp "$document" "$stage/Documentation/$document"
done
cp Engine/internal/remote/README.md "$stage/Documentation/Engine/internal/remote/README.md"
cp docs/investigation.md docs/offline-service-contract.md "$stage/Documentation/docs/"
# Ship the current sanitized acceptance record, not historical raw fixtures,
# machine paths or reports for retired integrations.
for evidence in docs/validation-file-operations-0.2.13.json docs/validation-unmount-0.2.10.json docs/validation-thumbnails-0.2.9.json docs/validation-local-open-0.2.8.json docs/validation-usability-0.2.7.json docs/validation-optimization-0.2.6.json; do
  [[ -f "$evidence" ]] || { echo "Missing final acceptance record: $evidence" >&2; exit 2; }
  cp "$evidence" "$stage/Documentation/$evidence"
done
cp Engine/third_party/rclone/PATCHES.md "$stage/Documentation/Engine/third_party/rclone/"
cat > "$stage/安装与迁移.md" <<'INSTRUCTIONS'
# CloudMount 0.2.13 本机安装

本版本增加 Sheru 跨连接与本地拖入复制、Option 复制、图标视图拖放及新建文件与文件夹自动编号。保留快速导航后的粘贴目标保护、复制路径、在 Finder 中显示和目录展开恢复。保留 Sheru 原生视图中完整缓存的 .ai 文件生成内容缩略图，提供空格 Quick Look、所有普通文件直接打开、打开方式及文件夹拖入 Favorites。保留同步图标与 VectorCraft 原位编辑。保留自定义挂载位置、收藏、快捷删除及目录展开状态。保留原生视图、离线右键操作、单一侧栏入口和永久删除策略。

先在旧应用中安全推出连接，等待写回完成并正常退出，再将 CloudMount.app 拖到 Applications。

[迁移步骤](Documentation/docs/migration-0.2.md) · [本版使用与界面实测](Documentation/docs/file-operations-0.2.13.md) · [服务性能与故障实测](Documentation/docs/optimization-0.2.6.md)

本包 Sheru/ 仅含 CloudMount 连接器和本机兼容桥接源码，不含修改后的 Sheru 应用。桥接只接受核验过的官方 arm64 0.1.17，完整备份、签名范围及回退方式见文档。仅安装连接器不能启用逐文件徽标。Marta 插件不再随本版本分发。

本机包使用 ad hoc 签名，尚未公证；Finder 普通窗口图标的验收状态请查看附带记录。
INSTRUCTIONS
if [[ -d Vendor/licenses ]]; then /usr/bin/ditto Vendor/licenses "$stage/Documentation/Vendor/licenses"; fi
mkdir -p "$stage/Sheru"
cp integrations/sheru/manifest.json integrations/sheru/extension.js integrations/sheru/install.sh integrations/sheru/README.md integrations/sheru/patch-native.py integrations/sheru/native-bridge.swift integrations/sheru/native-badges.swift integrations/sheru/native-watch.swift integrations/sheru/native-runtime.swift integrations/sheru/native-actions.swift integrations/sheru/native-open.swift integrations/sheru/native-open-tests.swift integrations/sheru/native-thumbnails.swift integrations/sheru/native-thumbnails-tests.swift integrations/sheru/native-thumbnail-render.swift integrations/sheru/native-preview.swift integrations/sheru/native-preview-tests.swift integrations/sheru/native-navigation.swift integrations/sheru/native-navigation-tests.swift integrations/sheru/native-path-actions.swift integrations/sheru/native-path-actions-tests.swift integrations/sheru/native-file-drag.swift integrations/sheru/native-file-drag-tests.swift integrations/sheru/native-grid-drag.swift integrations/sheru/native-grid-drag-tests.swift integrations/sheru/native-create.swift integrations/sheru/native-create-tests.swift integrations/sheru/native-transfer-tests.swift integrations/sheru/native-favorites-drag-tests.swift integrations/sheru/native-open-with.swift integrations/sheru/native-favorites-drag.swift integrations/sheru/native-thumbnail-render-tests.swift integrations/sheru/native-bootstrap.m integrations/sheru/native-bridge-tests.swift integrations/sheru/native-watch-tests.swift integrations/sheru/native-actions-tests.swift integrations/sheru/test_runner.py "$stage/Sheru/"
mkdir -p "$stage/Documentation/integrations/sheru"
cp integrations/sheru/README.md "$stage/Documentation/integrations/sheru/"
cp dist/build-manifest.json "$stage/Documentation/build-manifest.json"
dmg="$PWD/dist/CloudMount-$version-$arch.dmg"
zip="$PWD/dist/CloudMount-$version-$arch.zip"
/usr/bin/hdiutil create -volname "CloudMount $version" -srcfolder "$stage" -format UDZO -ov "$dmg"
rm -f "$zip"
/usr/bin/ditto -c -k --sequesterRsrc "$stage" "$zip"
"$cloudmount_uv" run python scripts/normalize-zip-utf8.py "$zip"
/usr/bin/shasum -a 256 "$dmg" "$zip" > "$PWD/dist/SHA256SUMS.txt"
echo "Packaged: $dmg"
echo "Packaged: $zip"
