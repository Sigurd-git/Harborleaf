#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)" == Linux ]] || { echo "This build targets Linux." >&2; exit 1; }
repo=$PWD
out=${HARBORLEAF_OUTPUT_DIR:-"$repo/dist/linux"}
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
source scripts/build-image-kernels.sh
cd Engine
toolchain=$(awk '$1 == "go" {print "go" $2; exit}' go.mod)
go_arch=$(GOTOOLCHAIN="$toolchain" "${HARBORLEAF_GO:-go}" env GOARCH)
build_image_kernels "$repo" linux "$go_arch"
CGO_ENABLED=1 GOTOOLCHAIN="$toolchain" "${HARBORLEAF_GO:-go}" build ${image_kernel_flags[@]+"${image_kernel_flags[@]}"} -mod=readonly -trimpath -buildvcs=false -o "$out/harborleaf" ./cmd/harborleaf-service
cd "$repo"
cp LICENSE docs/linux.md docs/linux.en.md docs/linux-gui.md docs/linux-gui.en.md "$out/"
install -m 755 LinuxGUI/harborleaf-gui LinuxGUI/install-desktop.sh "$out/"
install -m 644 LinuxGUI/launch-gui.py "$out/"
mkdir -p "$out/harborleaf_gui"
install -m 644 LinuxGUI/harborleaf_gui/*.py LinuxGUI/harborleaf_gui/{harborleaf.png,harbor-coast.jpg} "$out/harborleaf_gui/"
mkdir -p "$out/ThirdPartyLicenses"
cp -R Vendor/licenses/. "$out/ThirdPartyLicenses/"
copy_rust_image_kernel_notices "$out/ThirdPartyLicenses"
cp Vendor/rclone/LICENSE "$out/ThirdPartyLicenses/rclone-LICENSE"
python3 scripts/release-manifest.py --linux-licenses "$out" --go-binary "${HARBORLEAF_GO:-go}"
