#!/bin/sh
set -eu
umask 077

source_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
install_dir="${HOME:?HOME must be set}/.sheru/connectors/cloudmount"
prefs_domain="tech.typesafe.sheru"
prefs_key="SheruConnectors"
runner="/Applications/Sheru.app/Contents/Resources/sheru-extension-runner"
ctl="/Applications/CloudMount.app/Contents/MacOS/cloudmountctl"
plist_buddy="/usr/libexec/PlistBuddy"
plutil="/usr/bin/plutil"

if [ ! -x "$runner" ]; then
  echo "Sheru extension runner not found: $runner" >&2
  exit 1
fi
if [ ! -x "$ctl" ]; then
  echo "CloudMount CLI not found: $ctl (build/install the CLI first)" >&2
  exit 1
fi
if [ ! -x "$plist_buddy" ]; then
  echo "PlistBuddy not found: $plist_buddy" >&2
  exit 1
fi
if [ ! -x "$plutil" ]; then
  echo "plutil not found: $plutil" >&2
  exit 1
fi
if pgrep -x Sheru >/dev/null 2>&1; then
  echo "Sheru is running. Quit Sheru before updating connector preferences to avoid overwriting concurrent changes." >&2
  exit 1
fi

mkdir -p "$install_dir"
install -m 0644 "$source_dir/manifest.json" "$install_dir/manifest.json"
install -m 0644 "$source_dir/extension.js" "$install_dir/extension.js"

# Export the current domain first so the backup and import preserve every other setting.
backup_root="$HOME/Library/Application Support/CloudMount/Sheru-preferences-backup"
mkdir -p "$backup_root"
stamp=$(date '+%Y%m%d-%H%M%S')
backup_dir=$(mktemp -d "$backup_root/$prefs_domain-$stamp.XXXXXX")
backup="$backup_dir/original.plist"
staged="$backup_dir/updated.plist"
if defaults read "$prefs_domain" >/dev/null 2>&1; then
  if ! defaults export "$prefs_domain" "$backup"; then
    echo "Could not back up existing Sheru preference domain: $prefs_domain" >&2
    exit 1
  fi
  cp -p "$backup" "$staged"
else
  # Preserve the original absent-domain state as a marker and stage a fresh plist.
  : > "$backup_dir/$prefs_domain.absent"
  cat > "$staged" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict/></plist>
PLIST
fi

ensure_dict() {
  key_path=$1
  if "$plist_buddy" -c "Print $key_path" "$staged" >/dev/null 2>&1; then
    value_type=$("$plist_buddy" -c "Print $key_path" "$staged" 2>/dev/null | sed -n '1p')
    case "$value_type" in
      *Dict*) ;;
      *) echo "Preference key is not a dictionary: $key_path" >&2; exit 1 ;;
    esac
  else
    "$plist_buddy" -c "Add $key_path dict" "$staged" >/dev/null
  fi
}

ensure_dict ":$prefs_key"
ensure_dict ":$prefs_key:cloudmount"
for setting in validated enabled; do
  pref_path=":$prefs_key:cloudmount:$setting"
  if "$plist_buddy" -c "Print $pref_path" "$staged" >/dev/null 2>&1; then
    if [ "$("$plutil" -extract "$prefs_key.cloudmount.$setting" raw -expect bool "$staged" 2>/dev/null || true)" = "true" ]; then
      "$plist_buddy" -c "Set $pref_path true" "$staged" >/dev/null
    else
      "$plist_buddy" -c "Delete $pref_path" "$staged" >/dev/null
      "$plist_buddy" -c "Add $pref_path bool true" "$staged" >/dev/null
    fi
  else
    "$plist_buddy" -c "Add $pref_path bool true" "$staged" >/dev/null
  fi
done
defaults import "$prefs_domain" "$staged"
verified="$backup_dir/verified.plist"
if ! defaults export "$prefs_domain" "$verified"; then
  echo "Could not read back Sheru connector preferences" >&2
  exit 1
fi
if [ "$("$plist_buddy" -c "Print :$prefs_key:cloudmount:validated" "$verified")" != "true" ] ||
   [ "$("$plist_buddy" -c "Print :$prefs_key:cloudmount:enabled" "$verified")" != "true" ]; then
  echo "Sheru connector preferences did not verify after import" >&2
  exit 1
fi
echo "Installed CloudMount Sheru connector at $install_dir"
echo "Backed up previous Sheru preference state under $backup_dir (or recorded that the domain was absent)."
echo "Enabled and validated only $prefs_key.cloudmount; other Sheru preferences were preserved."
echo "Sheru host.exec is allow-listed for the app-bundled CLI at $ctl."
echo "Restart Sheru to load the connector; no CloudMount connection data or credentials are copied."
