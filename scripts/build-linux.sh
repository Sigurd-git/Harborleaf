#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)" == Linux ]] || { echo "This build targets Linux." >&2; exit 1; }
repo=$PWD
out=${HARBORLEAF_OUTPUT_DIR:-"$repo/dist/linux"}
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
cd Engine
toolchain=$(awk '$1 == "go" {print "go" $2; exit}' go.mod)
CGO_ENABLED=1 GOTOOLCHAIN="$toolchain" "${HARBORLEAF_GO:-go}" build -mod=readonly -trimpath -buildvcs=false -o "$out/harborleaf" ./cmd/harborleaf-service
cd "$repo"
cp LICENSE docs/linux.md docs/linux.en.md "$out/"
mkdir -p "$out/ThirdPartyLicenses"
cp -R Vendor/licenses/. "$out/ThirdPartyLicenses/"
cp Vendor/rclone/LICENSE "$out/ThirdPartyLicenses/rclone-LICENSE"
python3 scripts/release-manifest.py --linux-licenses "$out" --go-binary "${HARBORLEAF_GO:-go}"
