#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd -P)
cd "$repo"
scratch="$repo/.build/finder-optimization-0.2.1"
output="$scratch/checks"
mkdir -p "$output"
swift build --scratch-path "$scratch" -j 4 > "$output/main-build.log" 2>&1
# This macOS SwiftPM installation uses the native Xcode build layout.
products="$scratch/out/Products/Debug"
if [[ ! -f "$products/libHarborleafCore.a" ]]; then
  echo "HarborleafCore static library not found in native build products" >&2
  exit 1
fi
# Native SwiftPM derives the compiler package name from the checkout identity.
package_name=$(basename "$repo" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sed 's/[^a-z0-9_]/_/g')
xcrun swiftc -swift-version 5 -warnings-as-errors -parse-as-library \
  -package-name "$package_name" -I "$products" -L "$products" -lHarborleafCore \
  -Xcc "-fmodule-map-file=$scratch/out/Intermediates.noindex/GeneratedModuleMaps/CodexZstd.modulemap" \
  "$products/CodexZstd.o" \
  Sources/Harborleaf/FinderBridge.swift Tests/HarborleafFinderChecks/HostSnapshotChecks.swift \
  -o "$output/host-snapshot-checks"
"$output/host-snapshot-checks" "$output/host-snapshot.json" | tee "$output/host-checks.log"
xcrun swiftc -swift-version 5 -warnings-as-errors -parse-as-library \
  -framework FinderSync -framework AppKit Sources/HarborleafFinder/*.swift \
  Tests/HarborleafFinderChecks/FinderContractChecks.swift -o "$output/finder-contract-checks"
"$output/finder-contract-checks" "$output/host-snapshot.json" "$output/commands" | tee "$output/contract-checks.log"
xcrun swiftc -swift-version 5 -warnings-as-errors -parse-as-library -framework AppKit \
  Sources/HarborleafFinder/FinderSnapshot.swift Sources/HarborleafFinder/FinderCommand.swift \
  Sources/HarborleafFinder/BadgeImages.swift scripts/finder-probe/Checks.swift \
  -o "$output/existing-finder-checks"
"$output/existing-finder-checks" "$output/existing-artifacts" | tee "$output/existing-checks.log"
for arch in arm64 x86_64; do
  xcrun swiftc -swift-version 5 -warnings-as-errors -O -parse-as-library -application-extension \
    -target "$arch-apple-macosx14.0" -module-name HarborleafFinder \
    -framework FinderSync -framework AppKit -Xlinker -e -Xlinker _NSExtensionMain \
    Sources/HarborleafFinder/*.swift -o "$output/HarborleafFinder-$arch"
done
echo "PASS isolated main build, host/extension contract, existing checks and two-architecture extension compile"
echo "No installed apps, Finder sessions, extension registrations or production mounts changed."
