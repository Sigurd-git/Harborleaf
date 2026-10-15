#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
cd "$repo"
scratch="$repo/.build/finder-optimization-0.2.1"
output="$scratch/checks"
mkdir -p "$output"
swift build --scratch-path "$scratch" -j 4 > "$output/main-build.log" 2>&1
# This macOS SwiftPM installation uses the native Xcode build layout.
products="$scratch/out/Products/Debug"
if [[ ! -f "$products/libCloudMountCore.a" ]]; then
  echo "CloudMountCore static library not found in native build products" >&2
  exit 1
fi
xcrun swiftc -swift-version 5 -warnings-as-errors -parse-as-library \
  -I "$products" -L "$products" -lCloudMountCore \
  Sources/CloudMount/FinderBridge.swift Tests/CloudMountFinderChecks/HostSnapshotChecks.swift \
  -o "$output/host-snapshot-checks"
"$output/host-snapshot-checks" "$output/host-snapshot.json" | tee "$output/host-checks.log"
xcrun swiftc -swift-version 5 -warnings-as-errors -parse-as-library \
  Sources/CloudMountFinder/FinderSnapshot.swift Sources/CloudMountFinder/FinderCommand.swift \
  Tests/CloudMountFinderChecks/FinderContractChecks.swift -o "$output/finder-contract-checks"
"$output/finder-contract-checks" "$output/host-snapshot.json" "$output/commands" | tee "$output/contract-checks.log"
xcrun swiftc -swift-version 5 -warnings-as-errors -parse-as-library -framework AppKit \
  Sources/CloudMountFinder/FinderSnapshot.swift Sources/CloudMountFinder/FinderCommand.swift \
  Sources/CloudMountFinder/BadgeImages.swift scripts/finder-probe/Checks.swift \
  -o "$output/existing-finder-checks"
"$output/existing-finder-checks" "$output/existing-artifacts" | tee "$output/existing-checks.log"
for arch in arm64 x86_64; do
  xcrun swiftc -swift-version 5 -warnings-as-errors -O -parse-as-library -application-extension \
    -target "$arch-apple-macosx14.0" -module-name CloudMountFinder \
    -framework FinderSync -framework AppKit -Xlinker -e -Xlinker _NSExtensionMain \
    Sources/CloudMountFinder/*.swift -o "$output/CloudMountFinder-$arch"
done
echo "PASS isolated main build, host/extension contract, existing checks and two-architecture extension compile"
echo "No installed apps, Finder sessions, extension registrations or production mounts changed."
