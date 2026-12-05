#!/bin/bash
set -euo pipefail
plugin_source="$(cd "$(dirname "$0")" && pwd)"
[[ -f "$plugin_source/libharborleaf.so" && -f "$plugin_source/init.lua" ]] || {
  echo 'Use the built Marta-Harborleaf folder, or run integrations/marta/build.sh first.' >&2; exit 2;
}
[[ -x /Applications/Marta.app/Contents/MacOS/Marta && -x /Applications/Harborleaf.app/Contents/MacOS/harborleafctl ]] || {
  echo 'Install Marta and Harborleaf before this plugin.' >&2; exit 2;
}
if /usr/bin/pgrep -f '^/Applications/Marta.app/Contents/MacOS/Marta([[:space:]]|$)' >/dev/null; then
  echo 'Quit Marta normally before installing the plugin.' >&2; exit 2
fi
/usr/bin/codesign --verify --strict "$plugin_source/libharborleaf.so"
plugin_target="$HOME/Library/Application Support/org.yanex.marta/Plugins/harborleaf"
if [[ -e "$plugin_target" ]]; then
  backup="$HOME/Library/Application Support/Harborleaf/Marta-backups/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$backup"
  /usr/bin/ditto "$plugin_target" "$backup/harborleaf"
fi
mkdir -p "$plugin_target"
cp "$plugin_source/init.lua" "$plugin_source/libharborleaf.so" "$plugin_source/README.md" "$plugin_target/"
if [[ -f "$plugin_source/plugin-manifest.json" ]]; then cp "$plugin_source/plugin-manifest.json" "$plugin_target/"; fi
chmod 755 "$plugin_target/libharborleaf.so"
echo "Installed official-API plugin: $plugin_target"
