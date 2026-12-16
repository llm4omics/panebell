#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
dest="$HOME/.local/lib/panebell"
mkdir -p "$dest/host"
for extension in "$root"/host/panebell-*.js "$root"/host/app-activity.cjs; do
    [ -f "$extension" ] || continue
    plugin=$(mktemp "$dest/host/.install.XXXXXX")
    install -m 644 "$extension" "$plugin"
    mv "$plugin" "$dest/host/$(basename "$extension")"
done
tmp=$(mktemp "$dest/.install.XXXXXX")
install -m 755 "$root/panebell.py" "$tmp"
mv "$tmp" "$dest/panebell.py"
printf 'Installed %s/panebell.py\n' "$dest"
