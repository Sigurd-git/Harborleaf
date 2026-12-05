#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
app="${1:-$repo/.build/finder-probe-v02/HarborleafFinderProbeV02.app}"
extension="$app/Contents/PlugIns/HarborleafFinder.appex"
[[ "$app" == *.app ]] || exit 2
[[ $(/usr/bin/plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist") == com.sigurd.harborleaf.probe.v02 ]] || exit 2
[[ $(/usr/bin/plutil -extract CFBundleIdentifier raw "$extension/Contents/Info.plist") == com.sigurd.harborleaf.probe.v02.finder ]] || exit 2
/usr/bin/codesign --verify --deep --strict "$app"
# This explicit launch helper only registers/enables the isolated v02 probe.
/usr/bin/pluginkit -a "$extension"
/usr/bin/pluginkit -e use -i com.sigurd.harborleaf.probe.v02.finder
/usr/bin/open "$app" --args --window
echo "Launched isolated probe. Finder UI validation is still pending."
