#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
app="${1:-$repo/.build/finder-probe-v02/CloudMountFinderProbeV02.app}"
identity="${2:-${CLOUDMOUNT_SIGN_IDENTITY:--}}"
[[ "$app" == *.app ]] || { echo "Output must be an .app path" >&2; exit 2; }
arch="${CLOUDMOUNT_ARCH:-$(uname -m)}"
sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
mkdir -p "$app/Contents/MacOS"
info="$app/Contents/Info.plist"
if [[ -e "$info" ]]; then
  existing_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$info")
  [[ "$existing_id" == com.sigurd.cloudmount.probe.v02 ]] || { echo "Refusing to replace unrelated host" >&2; exit 2; }
fi
/usr/bin/xcrun swiftc -swift-version 5 -O -parse-as-library -D CLOUDMOUNT_FINDER_PROBE \
  -sdk "$sdk" -target "$arch-apple-macosx${CLOUDMOUNT_MIN_MACOS:-14.0}" -framework AppKit \
  "$repo/scripts/finder-probe/Host.swift" "$repo/scripts/finder-probe/ProbeEvents.swift" \
  "$repo/Sources/CloudMountFinder/FinderSnapshot.swift" "$repo/Sources/CloudMountFinder/FinderCommand.swift" \
  -o "$app/Contents/MacOS/CloudMountFinderProbeV02"
cat > "$info" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CloudMountFinderProbeV02</string>
<key>CFBundleIdentifier</key><string>com.sigurd.cloudmount.probe.v02</string>
<key>CFBundleName</key><string>CloudMount Finder 0.2 Probe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2</string>
<key>CFBundleVersion</key><string>2</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign "$identity" --entitlements "$repo/entitlements/FinderProbeHost.entitlements" "$app"
bash "$repo/scripts/build-finder.sh" "$app" "$identity" --probe
echo "Probe built without launch or registration: $app"
