#!/bin/bash
# Populate the same artwork in the shipping app and both validation bundles.
set -euo pipefail
cd "$(dirname "$0")/.."
resources=${1:?App resources directory required}
iconset=${2:?Path to the working .iconset directory required}
/usr/bin/swift scripts/make-icon.swift "$iconset"
/usr/bin/iconutil -c icns "$iconset" -o "$resources/AppIcon.icns"
cp Assets/HarborleafMenu.png Assets/HarborCoast.jpg "$resources/"
