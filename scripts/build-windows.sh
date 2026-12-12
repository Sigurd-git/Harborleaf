#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
out=${HARBORLEAF_OUTPUT_DIR:-"$repo/dist/windows"}
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work=$(mktemp -d "$out/.build-XXXXXX")
mkdir -p "$repo/Engine/bin"
build=$(mktemp -d "$repo/Engine/bin/windows-XXXXXX")
trap 'rm -rf "$work" "$build"' EXIT
go_binary=${HARBORLEAF_GO:-go}
read -r version toolchain < <(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print(r["version"],r["go_toolchain"])' "$repo/release.json")
export GOTOOLCHAIN="$toolchain"
cc=${HARBORLEAF_WINDOWS_CC:-x86_64-w64-mingw32-gcc}

winfsp_include=${WINFSP_INCLUDE:-}
winfsp_license=${WINFSP_LICENSE:-}
if [[ -z "$winfsp_include" ]]; then
    curl --fail --silent --show-error --location --retry 2 \
        https://codeload.github.com/winfsp/winfsp/tar.gz/refs/tags/v2.1 -o "$work/winfsp.tar.gz"
    python3 - "$work/winfsp.tar.gz" <<'PY'
import hashlib
import pathlib
import sys

archive = pathlib.Path(sys.argv[1])
expected = "90362446cd31dee56cec0931716ebc12def6abf1307f43d68d7677f1e3ddaad9"
if hashlib.sha256(archive.read_bytes()).hexdigest() != expected:
    raise SystemExit("WinFsp source checksum mismatch")
PY
    tar -xzf "$work/winfsp.tar.gz" -C "$work"
    winfsp_include="$work/winfsp-2.1/inc/fuse"
    winfsp_license="$work/winfsp-2.1/License.txt"
fi
[[ -f "$winfsp_include/fuse.h" && -f "$winfsp_license" ]] || {
    echo "Set WINFSP_INCLUDE to the WinFsp SDK inc/fuse directory and WINFSP_LICENSE to its license." >&2
    exit 1
}

package="Harborleaf-$version-windows-x86_64"
app="$work/$package"
mkdir -p "$app/ThirdPartyLicenses"
cd "$repo/Engine"
src="$repo/Engine/cmd/harborleaf-windows"
cp -R "$src/." "$build/"
"$go_binary" tool rsrc -arch amd64 -manifest "$src/harborleaf.manifest" \
    -ico "$repo/Assets/Harborleaf.ico" -o "$build/resources_windows_amd64.syso"

export GOOS=windows GOARCH=amd64 CGO_ENABLED=1 CC="$cc"
export CPATH="$winfsp_include${CPATH:+:$CPATH}"
source "$repo/scripts/build-image-kernels.sh"
build_image_kernels "$repo" windows amd64
"$go_binary" build ${image_kernel_flags[@]+"${image_kernel_flags[@]}"} -mod=readonly -trimpath -buildvcs=false \
    -ldflags="-H windowsgui -extldflags=-Wl,--subsystem,windows -X main.version=$version" \
    -o "$app/Harborleaf.exe" "./bin/$(basename "$build")"
if [[ "${HARBORLEAF_WINDOWS_TESTS:-0}" == 1 ]]; then
    "$go_binary" test -c ${image_kernel_flags[@]+"${image_kernel_flags[@]}"} -mod=readonly -trimpath -o "$out/Harborleaf-windows-x86_64.test.exe" ./cmd/harborleaf-windows
    "$go_binary" test -c ${image_kernel_flags[@]+"${image_kernel_flags[@]}"} -mod=readonly -trimpath -o "$out/Harborleaf-imagecompare-x86_64.test.exe" ./internal/imagecompare
fi

"$go_binary" mod download github.com/jchv/go-webview2 github.com/jchv/go-winloader github.com/winfsp/cgofuse
webview=$("$go_binary" list -mod=readonly -m -f '{{.Dir}}' github.com/jchv/go-webview2)
winloader=$("$go_binary" list -mod=readonly -m -f '{{.Dir}}' github.com/jchv/go-winloader)
cgofuse=$("$go_binary" list -mod=readonly -m -f '{{.Dir}}' github.com/winfsp/cgofuse)
cp "$webview/webviewloader/sdk/x64/WebView2Loader.dll" "$app/"
cp "$repo"/{LICENSE,CHANGELOG.md} "$repo"/docs/{windows.md,windows.en.md} "$app/"
cp -R "$repo/Vendor/licenses/." "$app/ThirdPartyLicenses/"
cp "$repo/Vendor/rclone/LICENSE" "$app/ThirdPartyLicenses/rclone-LICENSE"
copy_rust_image_kernel_notices "$app/ThirdPartyLicenses"
cp "$webview/LICENSE" "$app/ThirdPartyLicenses/go-webview2-LICENSE"
cp "$webview/webviewloader/sdk/LICENSE.txt" "$app/ThirdPartyLicenses/WebView2Loader-LICENSE.txt"
cp "$winloader/LICENSE.md" "$app/ThirdPartyLicenses/go-winloader-LICENSE.md"
cp "$cgofuse/LICENSE.txt" "$app/ThirdPartyLicenses/cgofuse-LICENSE.txt"
cp "$winfsp_license" "$app/ThirdPartyLicenses/WinFsp-SDK-LICENSE.txt"

python3 - "$app" "$out" <<'PY'
import hashlib
from pathlib import Path
import struct
import sys
from zipfile import ZIP_DEFLATED, ZipFile

app, out = map(Path, sys.argv[1:])
for name, gui in (("Harborleaf.exe", True), ("WebView2Loader.dll", False)):
    data = (app / name).read_bytes()
    pe = struct.unpack_from("<I", data, 0x3c)[0]
    if (data[pe:pe+4], struct.unpack_from("<H", data, pe + 4)[0],
        struct.unpack_from("<H", data, pe + 24)[0]) != (b"PE\0\0", 0x8664, 0x20b):
        raise SystemExit(f"{name} must be a 64-bit x86-64 Windows binary")
    if gui and struct.unpack_from("<H", data, pe + 24 + 68)[0] != 2:
        raise SystemExit(f"{name} does not use the Windows GUI subsystem")
archive = out / (app.name + ".zip")
staged = app.parent / archive.name
with ZipFile(staged, "w", ZIP_DEFLATED, compresslevel=6) as zipfile:
    for file in sorted(app.rglob("*")):
        if file.is_file():
            zipfile.write(file, file.relative_to(app.parent).as_posix())
with ZipFile(staged) as zipfile:
    if zipfile.testzip() is not None:
        raise SystemExit("Windows archive CRC check failed")
staged.replace(archive)
with archive.open("rb") as contents:
    digest = hashlib.file_digest(contents, "sha256").hexdigest()
(out / "SHA256SUMS.txt").write_text(f"{digest}  {archive.name}\n", encoding="ascii")
print(archive)
PY
