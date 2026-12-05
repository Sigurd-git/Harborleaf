#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
app="${1:-$repo/.build/finder-probe-v02/HarborleafFinderProbeV02.app}"
extension="$app/Contents/PlugIns/HarborleafFinder.appex"
bundle_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$extension/Contents/Info.plist")
case "$bundle_id" in
  com.sigurd.harborleaf.finder|com.sigurd.harborleaf.probe.finder|com.sigurd.harborleaf.probe.v02.finder) ;;
  *) echo "Not a Harborleaf Finder extension" >&2; exit 2 ;;
esac
/usr/bin/sw_vers
/usr/bin/xcrun swiftc --version
/usr/bin/plutil -p "$extension/Contents/Info.plist"
/usr/bin/codesign --verify --deep --strict "$app"
/usr/bin/codesign -d --entitlements :- "$extension"
/usr/bin/pluginkit -m -A -D -v -i "$bundle_id"
/usr/bin/log show --last 10m --style compact --predicate \
  'process == "HarborleafFinder" AND (subsystem == "com.sigurd.harborleaf.finder" OR subsystem == "com.apple.FinderSync")'
echo "Read-only inspection complete. Registration/signatures alone do not verify Finder badges."
