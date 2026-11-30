#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
output="$repo/.build/finder-validation"
mkdir -p "$output"
arch="${CLOUDMOUNT_ARCH:-$(uname -m)}"
sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
# The compile fixture below has no LSMinimumSystemVersion for build-finder.sh to read.
export CLOUDMOUNT_MIN_MACOS="${CLOUDMOUNT_MIN_MACOS:-14.0}"
target="$arch-apple-macosx$CLOUDMOUNT_MIN_MACOS"
for script in "$repo/scripts/build-finder.sh" "$repo/scripts/finder-probe/"*.sh; do
  bash -n "$script"
done
/usr/bin/plutil -lint "$repo/entitlements/"*.entitlements
/usr/bin/xcrun swiftc -swift-version 5 -parse-as-library -sdk "$sdk" -target "$target" -framework AppKit \
  "$repo/Sources/CloudMountFinder/FinderSnapshot.swift" "$repo/Sources/CloudMountFinder/FinderCommand.swift" \
  "$repo/Sources/CloudMountFinder/BadgeImages.swift" "$repo/scripts/finder-probe/Checks.swift" \
  -o "$output/finder-code-checks"
"$output/finder-code-checks" "$output/code-check-artifacts" | tee "$output/code-checks.log"

# Build the actual release extension into a purpose-built fixture, never into
# the installed app or a main-app build. Preserve an extra entitlement to check
# that embedding does not discard existing host capabilities.
host="$output/CloudMount.app"
mkdir -p "$host/Contents/MacOS"
/usr/bin/xcrun swiftc -parse-as-library -sdk "$sdk" -target "$target" \
  "$repo/scripts/finder-probe/CompileHost.swift" -o "$host/Contents/MacOS/CompileHost"
cp "$repo/entitlements/CloudMountFinderHost.entitlements" "$output/compile-host.entitlements"
/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.application-groups' "$output/compile-host.entitlements"
/usr/bin/plutil -insert 'com\.apple\.security\.network\.client' -bool YES "$output/compile-host.entitlements"
cat > "$host/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CompileHost</string>
<key>CFBundleIdentifier</key><string>com.sigurd.cloudmount</string>
<key>CFBundleName</key><string>CloudMount compile fixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2</string>
<key>CFBundleVersion</key><string>2</string>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign - --entitlements "$output/compile-host.entitlements" "$host"
bash "$repo/scripts/build-finder.sh" "$host" - | tee "$output/formal-build.log"
/usr/bin/codesign -d --entitlements :- "$host" > "$output/verified-host.entitlements" 2>/dev/null
[[ $(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.network.client' "$output/verified-host.entitlements") == true ]]
[[ $(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups:0' "$output/verified-host.entitlements") == group.com.sigurd.cloudmount ]]
/usr/bin/xcrun nm -u "$host/Contents/PlugIns/CloudMountFinder.appex/Contents/MacOS/CloudMountFinder" | rg '_NSExtensionMain'
bash "$repo/scripts/finder-probe/build-host.sh" | tee "$output/probe-build.log"
probe_host="$repo/.build/finder-probe-v02/CloudMountFinderProbeV02.app/Contents/MacOS/CloudMountFinderProbeV02"
probe_root="$output/local-probe-root"
"$probe_host" --prepare "$probe_root"
"$probe_host" --report > "$output/host-smoke-report.json"
[[ $(/usr/bin/plutil -extract snapshot.roots.0 raw -o - "$output/host-smoke-report.json") == "$probe_root" ]]
echo "PASS signed CLI host publishes finderSnapshot Data readable by another process"
echo "PASS formal/probe compilation, entry point, host entitlement preservation and signatures"
echo "No launch, registration, extension settings, mounts, or Finder UI changed."
