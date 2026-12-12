#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
output="$repo/.build/finder-validation"
mkdir -p "$output"
arch="${HARBORLEAF_ARCH:-$(uname -m)}"
sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
# The compile fixture below has no LSMinimumSystemVersion for build-finder.sh to read.
export HARBORLEAF_MIN_MACOS="${HARBORLEAF_MIN_MACOS:-14.0}"
target="$arch-apple-macosx$HARBORLEAF_MIN_MACOS"
for script in "$repo/scripts/build-finder.sh" "$repo/scripts/finder-probe/"*.sh; do
  bash -n "$script"
done
/usr/bin/plutil -lint "$repo/entitlements/"*.entitlements
/usr/bin/xcrun swiftc -swift-version 5 -parse-as-library -sdk "$sdk" -target "$target" -framework AppKit \
  "$repo/Sources/HarborleafFinder/FinderSnapshot.swift" "$repo/Sources/HarborleafFinder/FinderCommand.swift" \
  "$repo/Sources/HarborleafFinder/BadgeImages.swift" "$repo/scripts/finder-probe/Checks.swift" \
  -o "$output/finder-code-checks"
"$output/finder-code-checks" "$output/code-check-artifacts" | tee "$output/code-checks.log"

# Build the actual release extension into a purpose-built fixture, never into
# the installed app or a main-app build. Preserve an extra entitlement to check
# that embedding does not discard existing host capabilities.
host="$output/Harborleaf.app"
mkdir -p "$host/Contents/MacOS"
/usr/bin/xcrun swiftc -parse-as-library -sdk "$sdk" -target "$target" \
  "$repo/scripts/finder-probe/CompileHost.swift" -o "$host/Contents/MacOS/CompileHost"
cp "$repo/entitlements/HarborleafFinderHost.entitlements" "$output/compile-host.entitlements"
/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.application-groups' "$output/compile-host.entitlements"
/usr/bin/plutil -insert 'com\.apple\.security\.network\.client' -bool YES "$output/compile-host.entitlements"
cat > "$host/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CompileHost</string>
<key>CFBundleIdentifier</key><string>com.sigurd.harborleaf</string>
<key>CFBundleName</key><string>Harborleaf compile fixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2</string>
<key>CFBundleVersion</key><string>2</string>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign - --entitlements "$output/compile-host.entitlements" "$host"
bash "$repo/scripts/build-finder.sh" "$host" - | tee "$output/formal-build.log"
extension="$host/Contents/PlugIns/HarborleafFinder.appex"
authorization_key=HarborleafFinderIntegrationAuthorized
group_key=com.apple.security.application-groups
/usr/bin/codesign -d --entitlements :- "$host" > "$output/verified-host.entitlements" 2>/dev/null
/usr/bin/codesign -d --entitlements :- "$extension" > "$output/verified-extension.entitlements" 2>/dev/null
[[ $(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.network.client' "$output/verified-host.entitlements") == true ]]
# An ad hoc build has no profile to authorize the App Group, so neither
# signature may name one and the extension must say the integration is off.
[[ $(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$output/verified-extension.entitlements") == true ]]
for signed in "$output/verified-host.entitlements" "$output/verified-extension.entitlements"; do
  if /usr/libexec/PlistBuddy -c "Print :$group_key" "$signed" >/dev/null 2>&1; then
    echo "Ad hoc build still claims an App Group: $signed" >&2; exit 1
  fi
done
[[ $(/usr/bin/plutil -extract "$authorization_key" raw -expect bool "$extension/Contents/Info.plist") == false ]]
[[ ! -e "$extension/Contents/embedded.provisionprofile" ]]
# A host that claims the integration cannot be completed with ad hoc signing.
claiming="$output/claiming/Harborleaf.app"
rm -rf "$output/claiming"
mkdir -p "$output/claiming"
/usr/bin/ditto "$host" "$claiming"
rm -rf "$claiming/Contents/PlugIns"
/usr/bin/plutil -insert "$authorization_key" -bool YES "$claiming/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$claiming"
if bash "$repo/scripts/build-finder.sh" "$claiming" - > "$output/claiming-build.log" 2>&1; then
  echo "build-finder.sh accepted an ad hoc host that claims Finder integration" >&2; exit 1
fi
[[ ! -e "$claiming/Contents/PlugIns" ]]
/usr/bin/xcrun nm -u "$extension/Contents/MacOS/HarborleafFinder" | /usr/bin/grep -F '_NSExtensionMain'
bash "$repo/scripts/finder-probe/build-host.sh" | tee "$output/probe-build.log"
probe_app="$repo/.build/finder-probe-v02/HarborleafFinderProbeV02.app"
for bundle in "$probe_app" "$probe_app/Contents/PlugIns/HarborleafFinder.appex"; do
  /usr/bin/codesign -d --entitlements :- "$bundle" 2>/dev/null > "$output/verified-probe.entitlements"
  [[ $(/usr/libexec/PlistBuddy -c "Print :$group_key:0" "$output/verified-probe.entitlements") == group.com.sigurd.harborleaf.probe.v02 ]]
done
probe_host="$repo/.build/finder-probe-v02/HarborleafFinderProbeV02.app/Contents/MacOS/HarborleafFinderProbeV02"
probe_root="$output/local-probe-root"
if [[ "${HARBORLEAF_PROBE_CHECK_APP_GROUP:-0}" == 1 ]]; then
  "$probe_host" --prepare "$probe_root"
  "$probe_host" --report > "$output/host-smoke-report.json"
  [[ $(/usr/bin/plutil -extract usesTestContainer raw -o - "$output/host-smoke-report.json") == false ]]
  echo "PASS signed CLI host publishes finderSnapshot.json in its App Group"
else
  probe_container=$(mktemp -d "$output/probe-container.XXXXXX")
  "$probe_host" --test-container "$probe_container" --prepare "$probe_root"
  "$probe_host" --test-container "$probe_container" --report > "$output/host-smoke-report.json"
  [[ $(/usr/bin/plutil -extract usesTestContainer raw -o - "$output/host-smoke-report.json") == true ]]
  [[ $(/usr/bin/plutil -extract roots.0 raw -o - "$probe_container/finderSnapshot.json") == "$probe_root" ]]
  echo "PASS signed CLI host publishes finderSnapshot.json in a temporary container without App Group access"
fi
[[ $(/usr/bin/plutil -extract snapshot.roots.0 raw -o - "$output/host-smoke-report.json") == "$probe_root" ]]
echo "PASS separate probe process reads the published snapshot"
echo "PASS formal/probe compilation, entry point, host entitlement preservation and signatures"
echo "PASS ad hoc build carries no App Group and reports Finder integration off; probe keeps its own group"
echo "No launch, registration, extension settings, mounts, or Finder UI changed."
