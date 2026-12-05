#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
marta_app="${HARBORLEAF_MARTA_APP:-/Applications/Marta.app}"
plugin_arch="${HARBORLEAF_ARCH:-$(uname -m)}"
output="${1:-$PWD/dist/Marta-Harborleaf}"
lua_root="$marta_app/Contents/Frameworks/LuaKit.framework/Versions/Current"
[[ -f "$lua_root/Resources/include/lua.h" ]] || { echo 'Marta Lua development headers not found' >&2; exit 2; }
mkdir -p "$output"
/usr/bin/swiftc -swift-version 5 -O -emit-library -target "$plugin_arch-apple-macosx14.0" -module-name HarborleafMarta \
  -import-objc-header integrations/marta/LuaBridge.h \
  -I "$lua_root/Resources/include" -L "$lua_root/Frameworks" -llua \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks/LuaKit.framework/Versions/Current/Frameworks \
  -framework AppKit integrations/marta/bridge.swift -o "$output/libharborleaf.so"
/usr/bin/codesign --force --sign - --identifier com.sigurd.harborleaf.marta "$output/libharborleaf.so"
cp integrations/marta/init.lua integrations/marta/README.md integrations/marta/install.sh "$output/"
/usr/bin/codesign --verify --strict "$output/libharborleaf.so"
"${HARBORLEAF_UV:-$HOME/.local/bin/uv}" run python - "$output" "$marta_app" <<'PY'
from pathlib import Path
import hashlib, json, plistlib, sys
output, app = map(Path, sys.argv[1:])
digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
info = plistlib.loads((app/'Contents/Info.plist').read_bytes())
manifest = {'pluginVersion':'0.2.4','apiVersion':'2.2','testedHostVersion':info['CFBundleShortVersionString'],
            'hostExecutableSha256':digest(app/'Contents/MacOS/Marta'),
            'files':{name:digest(output/name) for name in ['init.lua','libharborleaf.so','install.sh','README.md']}}
(output/'plugin-manifest.json').write_text(json.dumps(manifest,ensure_ascii=False,indent=2)+'\n')
PY
echo "Built Marta plugin: $output"
