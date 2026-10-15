#!/bin/bash
set -euo pipefail
plugin_source="$(cd "$(dirname "$0")" && pwd)"
[[ -f "$plugin_source/libcloudmount.so" && -f "$plugin_source/init.lua" ]] || {
  echo 'Use the built Marta-CloudMount folder, or run integrations/marta/build.sh first.' >&2; exit 2;
}
[[ -x /Applications/Marta.app/Contents/MacOS/Marta && -x /Applications/CloudMount.app/Contents/MacOS/cloudmountctl ]] || {
  echo 'Install Marta and CloudMount before this plugin.' >&2; exit 2;
}
if /usr/bin/pgrep -f '^/Applications/Marta.app/Contents/MacOS/Marta([[:space:]]|$)' >/dev/null; then
  echo 'Quit Marta normally before installing the plugin.' >&2; exit 2
fi
/usr/bin/codesign --verify --strict "$plugin_source/libcloudmount.so"
plugin_target="$HOME/Library/Application Support/org.yanex.marta/Plugins/cloudmount"
if [[ -e "$plugin_target" ]]; then
  backup="$HOME/Library/Application Support/CloudMount/Marta-backups/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$backup"
  /usr/bin/ditto "$plugin_target" "$backup/cloudmount"
fi
mkdir -p "$plugin_target"
cp "$plugin_source/init.lua" "$plugin_source/libcloudmount.so" "$plugin_source/README.md" "$plugin_target/"
if [[ -f "$plugin_source/plugin-manifest.json" ]]; then cp "$plugin_source/plugin-manifest.json" "$plugin_target/"; fi
chmod 755 "$plugin_target/libcloudmount.so"
echo "Installed official-API plugin: $plugin_target"
