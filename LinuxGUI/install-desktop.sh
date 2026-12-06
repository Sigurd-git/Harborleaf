#!/usr/bin/env bash
# Register the extracted application with the current user's desktop menu.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
launcher=$root/harborleaf-gui
data=${XDG_DATA_HOME:-"$HOME/.local/share"}
[[ "$data" == /* && -x "$launcher" ]] || exit 1
if [[ "$launcher" == *$'\n'* || "$launcher" == *$'\r'* ]]; then
  echo "Move Harborleaf to a directory without line breaks in its path." >&2
  exit 1
fi
exec_path=${launcher//\\/\\\\}
exec_path=${exec_path//\"/\\\"}
exec_path=${exec_path//\$/\\\$}
exec_path=${exec_path//\`/\\\`}
exec_path=${exec_path//%/%%}
exec_path=${exec_path//\\/\\\\}
icon_dir="$data/icons/hicolor/256x256/apps"
install -Dm644 "$root/harborleaf_gui/harborleaf.png" "$icon_dir/com.sigurd.harborleaf.linux.png"
apps=$data/applications
mkdir -p "$apps"
entry=$(mktemp "$apps/.harborleaf.XXXXXX")
trap 'rm -f -- "$entry"' EXIT
cat > "$entry" <<DESKTOP
[Desktop Entry]
Type=Application
Name=Harborleaf
Comment=Offline access and sync for server files
Comment[zh_CN]=离线访问和同步服务器文件
Exec=/usr/bin/env "$exec_path"
Icon=com.sigurd.harborleaf.linux
Categories=Network;FileTransfer;
Terminal=false
DESKTOP
chmod 644 "$entry"
mv -f -- "$entry" "$apps/com.sigurd.harborleaf.linux.desktop"
printf 'Registered Harborleaf in your application menu. Keep the extracted folder at %s.\n' "$root"
