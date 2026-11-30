#!/bin/bash
# Write signing entitlements that name the Developer ID team, so the embedded
# provisioning profile can authorize the App Group at launch.
set -euo pipefail
[[ $# -eq 4 ]] || { echo "Usage: $0 BASE.entitlements PROFILE.provisionprofile BUNDLE_ID OUTPUT" >&2; exit 2; }
base="$1" profile="$2" bundle_id="$3" output="$4"
[[ -f "$base" ]] || { echo "Missing entitlements: $base" >&2; exit 2; }
[[ -f "$profile" ]] || { echo "Missing provisioning profile: $profile" >&2; exit 2; }
decoded=$(mktemp)
trap 'rm -f "$decoded"' EXIT
/usr/bin/security cms -D -i "$profile" > "$decoded"
team=$(/usr/bin/plutil -extract TeamIdentifier.0 raw "$decoded")
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "Unexpected Team ID in $profile" >&2; exit 2; }
cp "$base" "$output"
for key in com.apple.application-identifier com.apple.developer.team-identifier; do
  /usr/libexec/PlistBuddy -c "Delete :$key" "$output" 2>/dev/null || true
done
/usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $team.$bundle_id" "$output"
/usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $team" "$output"
/usr/bin/plutil -lint "$output" >/dev/null
