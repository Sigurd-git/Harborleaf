#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="${1:-.test-work/sheru-native-tests}"
mkdir -p "$work"
sources=(integrations/sheru/native-{bridge,badges,watch,runtime,actions,open,thumbnails,thumbnail-render,preview,open-with,favorites-drag,navigation,path-actions,file-drag,grid-drag,create}.swift)
suites=("${@:2}")
if [[ ${#suites[@]} -eq 0 ]]; then suites=(bridge watch actions open thumbnails thumbnail-render preview favorites-drag navigation path-actions file-drag grid-drag create transfer); fi
for suite in "${suites[@]}"; do
  echo "Building and running $suite"
  module_args=(-module-name CloudMountNativeTests)
  [[ "$suite" != favorites-drag && "$suite" != file-drag && "$suite" != grid-drag ]] || module_args=(-module-name Sheru)
  /usr/bin/swiftc -swift-version 5 "${module_args[@]}" -framework AppKit "${sources[@]}" "integrations/sheru/native-$suite-tests.swift" -o "$work/$suite-tests" > "$work/$suite-build.log" 2>&1
  "$work/$suite-tests" > "$work/$suite-tests.log" 2>&1
  tail -1 "$work/$suite-tests.log"
done
