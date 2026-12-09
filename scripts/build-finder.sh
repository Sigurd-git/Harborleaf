#!/bin/bash
set -euo pipefail

usage() {
  echo "Usage: $0 HOST.app [SIGN_IDENTITY] [--probe]" >&2
  echo "Run after build-app.sh; embeds and signs only HarborleafFinder.appex and re-signs HOST.app." >&2
}
[[ $# -ge 1 && $# -le 3 ]] || { usage; exit 2; }
repo=$(cd "$(dirname "$0")/.." && pwd)
host_app=$(cd "$1" && pwd)
identity="${2:-${HARBORLEAF_SIGN_IDENTITY:--}}"
sign_flags=()
if [[ "$identity" != "-" ]]; then
  sign_flags=(--timestamp --options runtime)
fi
mode="${3:-}"
[[ "$mode" == "" || "$mode" == "--probe" ]] || { usage; exit 2; }
[[ "$host_app" == *.app && -f "$host_app/Contents/Info.plist" ]] || { usage; exit 2; }
host_executable=$(/usr/bin/plutil -extract CFBundleExecutable raw "$host_app/Contents/Info.plist")
[[ -f "$host_app/Contents/MacOS/$host_executable" ]] || { echo "Host executable missing" >&2; exit 2; }
arch="${HARBORLEAF_ARCH:-$(uname -m)}"
[[ "$arch" == arm64 || "$arch" == x86_64 ]] || { echo "Unsupported architecture: $arch" >&2; exit 2; }
minimum="${HARBORLEAF_MIN_MACOS:-$(/usr/bin/plutil -extract LSMinimumSystemVersion raw "$host_app/Contents/Info.plist")}"
version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$host_app/Contents/Info.plist")
build=$(/usr/bin/plutil -extract CFBundleVersion raw "$host_app/Contents/Info.plist")
sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
bundle_id=com.sigurd.harborleaf.finder
group=group.com.sigurd.harborleaf
extension_entitlements="$repo/entitlements/HarborleafFinder.entitlements"
extra_sources=()
swift_flags=()
if [[ "$mode" == --probe ]]; then
  bundle_id=com.sigurd.harborleaf.probe.v02.finder
  group=group.com.sigurd.harborleaf.probe.v02
  extension_entitlements="$repo/entitlements/FinderProbe.entitlements"
  extra_sources=("$repo/scripts/finder-probe/ProbeEvents.swift")
  swift_flags=(-D HARBORLEAF_FINDER_PROBE)
fi
host_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$host_app/Contents/Info.plist")
if [[ "$mode" == "" && "$host_id" == com.sigurd.harborleaf.validation ]]; then
  bundle_id="$host_id.finder"
fi
[[ "$bundle_id" == "$host_id".* ]] || {
  echo "Extension ID $bundle_id must be prefixed by host ID $host_id" >&2; exit 2;
}
# The host build decides whether this bundle may use the App Group. A missing
# or non-boolean value means no. Only a Developer ID signature backed by the
# extension's provisioning profile can honor a host that says yes. The probe
# keeps its own isolated group and never carries the flag.
authorization_key=HarborleafFinderIntegrationAuthorized
authorized=NO
if [[ $(/usr/bin/plutil -extract "$authorization_key" raw -expect bool "$host_app/Contents/Info.plist" 2>/dev/null || true) == true ]]; then
  [[ "$mode" == "" && "$identity" != "-" ]] || {
    echo "Host claims $authorization_key, which needs Developer ID signing of the formal extension." >&2; exit 2;
  }
  : "${HARBORLEAF_FINDER_PROVISIONING_PROFILE:?Developer ID signing needs the Finder extension provisioning profile.}"
  authorized=YES
fi
use_group=$authorized
if [[ "$mode" == --probe ]]; then
  use_group=YES
fi
mkdir -p "$repo/.build"
build_directory=$(mktemp -d "$repo/.build/finder-build.XXXXXX")
trap 'rm -rf "$build_directory"' EXIT
staged_extension="$build_directory/HarborleafFinder.appex"
mkdir -p "$staged_extension/Contents/MacOS"
info="$staged_extension/Contents/Info.plist"
/usr/bin/plutil -create xml1 "$info"
/usr/bin/plutil -insert CFBundleExecutable -string HarborleafFinder "$info"
/usr/bin/plutil -insert CFBundleIdentifier -string "$bundle_id" "$info"
/usr/bin/plutil -insert CFBundleName -string HarborleafFinder "$info"
/usr/bin/plutil -insert CFBundleDisplayName -string 'Harborleaf Finder' "$info"
/usr/bin/plutil -insert CFBundlePackageType -string 'XPC!' "$info"
/usr/bin/plutil -insert CFBundleShortVersionString -string "$version" "$info"
/usr/bin/plutil -insert CFBundleVersion -string "$build" "$info"
/usr/bin/plutil -insert LSMinimumSystemVersion -string "$minimum" "$info"
/usr/bin/plutil -insert CFBundleDevelopmentRegion -string zh-Hans "$info"
/usr/bin/plutil -insert NSExtension -json '{"NSExtensionAttributes":{},"NSExtensionPointIdentifier":"com.apple.FinderSync","NSExtensionPrincipalClass":"HarborleafFinderSync"}' "$info"
if [[ "$mode" == "" ]]; then
  /usr/bin/plutil -insert "$authorization_key" -bool "$authorized" "$info"
fi
echo "Compiling Finder Sync ($arch, macOS $minimum, $bundle_id)"
/usr/bin/xcrun swiftc -swift-version 5 -O -parse-as-library -application-extension \
  -sdk "$sdk" -target "$arch-apple-macosx$minimum" -module-name HarborleafFinder \
  -framework FinderSync -framework AppKit -Xlinker -e -Xlinker _NSExtensionMain \
  ${swift_flags[@]+"${swift_flags[@]}"} "$repo"/Sources/HarborleafFinder/*.swift ${extra_sources[@]+"${extra_sources[@]}"} \
  -o "$staged_extension/Contents/MacOS/HarborleafFinder"
/usr/bin/plutil -lint "$info" "$extension_entitlements"
if [[ "$authorized" == YES ]]; then
  cp "$HARBORLEAF_FINDER_PROVISIONING_PROFILE" "$staged_extension/Contents/embedded.provisionprofile"
  # The extension's profile authorizes the App Group only for its own team-scoped identifier.
  bash "$repo/scripts/team-entitlements.sh" "$extension_entitlements" \
    "$HARBORLEAF_FINDER_PROVISIONING_PROFILE" "$bundle_id" "$build_directory/HarborleafFinder.entitlements"
  extension_entitlements="$build_directory/HarborleafFinder.entitlements"
elif [[ "$use_group" == NO ]]; then
  # Without a profile macOS treats the group container as another app's data
  # and asks the user for access, so the extension keeps only its sandbox.
  cp "$extension_entitlements" "$build_directory/HarborleafFinder.entitlements"
  extension_entitlements="$build_directory/HarborleafFinder.entitlements"
  /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.application-groups' "$extension_entitlements"
fi
/usr/bin/codesign --force --sign "$identity" ${sign_flags[@]+"${sign_flags[@]}"} \
  --entitlements "$extension_entitlements" "$staged_extension"
/usr/bin/codesign --verify --strict "$staged_extension"

# Preserve all existing host entitlements, changing only the app group claim.
# Do not use --deep signing: the engine and other nested code keep their signatures.
host_entitlements="$build_directory/Host.entitlements"
/usr/bin/codesign -d --entitlements :- "$host_app" > "$host_entitlements" 2>/dev/null || {
  echo "Host must already be signed (run build-app.sh first)" >&2; exit 2;
}
if [[ ! -s "$host_entitlements" ]]; then
  /usr/bin/plutil -create xml1 "$host_entitlements"
fi
if [[ "$use_group" == NO ]]; then
  /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.application-groups' "$host_entitlements" 2>/dev/null || true
else
  if ! /usr/bin/plutil -extract 'com\.apple\.security\.application-groups' json -o - "$host_entitlements" > "$build_directory/groups.json" 2>/dev/null; then
    /usr/libexec/PlistBuddy -c 'Add :com.apple.security.application-groups array' "$host_entitlements"
  fi
  if ! /usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups' "$host_entitlements" | /usr/bin/grep -Fxq "    $group"; then
    /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups: string $group" "$host_entitlements"
  fi
fi
destination="$host_app/Contents/PlugIns/HarborleafFinder.appex"
if [[ -e "$destination" ]]; then
  existing_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$destination/Contents/Info.plist")
  [[ "$existing_id" == "$bundle_id" ]] || { echo "Refusing to replace unrelated extension $existing_id" >&2; exit 2; }
fi
mkdir -p "$host_app/Contents/PlugIns"
/usr/bin/ditto "$staged_extension" "$destination"
/usr/bin/codesign --force --sign "$identity" ${sign_flags[@]+"${sign_flags[@]}"} \
  --entitlements "$host_entitlements" "$host_app"
/usr/bin/codesign --verify --strict "$destination"
/usr/bin/codesign --verify --deep --strict "$host_app"
echo "Compiled, embedded and signature-verified: $destination"
if [[ "$use_group" == NO ]]; then
  echo "Finder integration is off in this build: no App Group entitlement in the host or the extension."
fi
echo "Finder callbacks and visible badges still require Finder UI validation. No pluginkit settings changed."
