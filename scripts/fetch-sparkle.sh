#!/bin/bash
set -euo pipefail

destination="${1:?Usage: fetch-sparkle.sh DESTINATION}"
version=2.10.1
sha256=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
cache="$(cd "$(dirname "$0")/.." && pwd)/.build/sparkle-downloads"
archive="$cache/Sparkle-$version.tar.xz"
has_expected_digest() {
  [[ -f "$1" && $(/usr/bin/shasum -a 256 "$1" | /usr/bin/cut -d ' ' -f 1) == "$sha256" ]]
}
if ! has_expected_digest "$archive"; then
  mkdir -p "$cache"
  download=$(mktemp "$cache/.Sparkle-$version.XXXXXX")
  trap 'rm -f "$download"' EXIT
  /usr/bin/curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --retry 3 "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" -o "$download"
  if ! has_expected_digest "$download"; then
    echo "Sparkle $version archive checksum does not match." >&2
    exit 1
  fi
  mv -f "$download" "$archive"
fi
mkdir -p "$destination"
/usr/bin/tar -xf "$archive" -C "$destination" ./Sparkle.framework ./LICENSE \
  ./bin/generate_keys ./bin/generate_appcast ./bin/sign_update
