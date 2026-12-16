#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
mkdir -p "${1:-"$root/build"}"
out=$(CDPATH= cd -- "${1:-"$root/build"}" && pwd -P)
stage=$(mktemp -d "$out/.panebell-build.XXXXXX")
app="$stage/PaneBell.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/helpers" "$app/Contents/Resources/host"
minimum=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$root/Info.plist")
target="$(uname -m)-apple-macosx$minimum"
(cd "$root" && swiftc -target "$target" -swift-version 5 -parse-as-library -O -framework AppKit -framework UserNotifications Sources/*.swift -o "$app/Contents/MacOS/PaneBell")
actual=$(otool -l "$app/Contents/MacOS/PaneBell" | awk '$1 == "minos" { print $2; exit }')
if [ "$actual" != "$minimum" ]; then
    printf 'Unexpected macOS deployment target %s (expected %s)\n' "$actual" "$minimum" >&2
    exit 1
fi
cp "$root/Info.plist" "$app/Contents/Info.plist"
cp "$root/panebell.py" "$app/Contents/Resources/panebell.py"
chmod 755 "$app/Contents/Resources/panebell.py"
for helper in "$root"/helpers/pb-*; do
    cp "$helper" "$app/Contents/Resources/helpers/$(basename "$helper")"
    chmod 755 "$app/Contents/Resources/helpers/$(basename "$helper")"
done
for script in "$root"/host/*.py "$root"/host/panebell-*.js "$root"/host/app-activity.cjs; do
    cp "$script" "$app/Contents/Resources/host/$(basename "$script")"
done
codesign --force --sign - --identifier org.panebell.console "$app"
codesign --verify --strict "$app"
backup=""
if [ -e "$out/PaneBell.app" ]; then
    backup=$(mktemp -d "${TMPDIR:-/tmp}/panebell-previous-build.XXXXXX")
    mv "$out/PaneBell.app" "$backup/previous-build.bundle_bak"
fi
if ! mv "$app" "$out/PaneBell.app"; then
    if [ -n "${backup:-}" ]; then mv "$backup/previous-build.bundle_bak" "$out/PaneBell.app"; fi
    exit 1
fi
rmdir "$stage"
