#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
lua_root="/Applications/Marta.app/Contents/Frameworks/LuaKit.framework/Versions/Current"
test_output=$(mktemp -d "$PWD/.test-work/marta-tests.XXXXXX")
trap 'rm -rf "$test_output"' EXIT
for test in policy runtime; do
  /usr/bin/swiftc -swift-version 5 -parse-as-library \
    -import-objc-header integrations/marta/LuaBridge.h -I "$lua_root/Resources/include" \
    -L "$lua_root/Frameworks" -llua -Xlinker -rpath -Xlinker "$lua_root/Frameworks" \
    -framework AppKit integrations/marta/bridge.swift "integrations/marta/$test-tests.swift" -o "$test_output/$test"
  "$test_output/$test"
done
