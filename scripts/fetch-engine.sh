#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
arch="${1:-$(uname -m)}"
[[ "$arch" == "x86_64" ]] && arch=amd64
[[ "$arch" == "arm64" || "$arch" == "amd64" ]] || { echo "Unsupported architecture: $arch" >&2; exit 1; }
version=$(/usr/bin/plutil -extract version raw -o - Vendor/rclone/manifest.json)
expected=$(/usr/bin/plutil -extract "$arch.sha256" raw -o - Vendor/rclone/manifest.json)
dir="Vendor/rclone/$arch"
mkdir -p "$dir"
archive="rclone-v$version-osx-$arch.zip"
if [[ ! -f "$dir/$archive" ]]; then
  /usr/bin/curl -fL --retry 3 "https://downloads.rclone.org/v$version/$archive" -o "$dir/$archive.download"
  mv "$dir/$archive.download" "$dir/$archive"
fi
actual=$(/usr/bin/shasum -a 256 "$dir/$archive" | /usr/bin/awk '{print $1}')
[[ "$actual" == "$expected" ]] || { echo "Engine checksum mismatch; refusing to build." >&2; exit 1; }
/usr/bin/unzip -qo "$dir/$archive" -d "$dir"
if ! /usr/bin/cmp -s "$dir/rclone-v$version-osx-$arch/rclone" "$dir/rclone"; then
  cp "$dir/rclone-v$version-osx-$arch/rclone" "$dir/rclone.new.$$"
  chmod 755 "$dir/rclone.new.$$"
  mv -f "$dir/rclone.new.$$" "$dir/rclone"
fi
cp "$dir/rclone-v$version-osx-$arch/README.txt" "$dir/README.txt"
echo "Verified rclone v$version ($arch): $actual"
