#!/bin/sh
set -eu
run_setup=0
if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    printf 'Usage: %s [--setup [panebell.py setup options...]]\n' "$0"
    exit 0
fi
if [ "${1:-}" = "--setup" ]; then
    run_setup=1
    shift
elif [ "$#" -gt 0 ]; then
    printf 'Unknown option: %s\nUsage: %s [--setup [panebell.py setup options...]]\n' "$1" "$0" >&2
    exit 1
fi
root=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
dest="${PANEBELL_APPS_DIR:-$HOME/Applications}"
cfg="${PANEBELL_CONFIG:-$HOME/.config/panebell/config.json}"
profile="${PANEBELL_CONSOLE_PROFILE:-$HOME/Library/Application Support/PaneBell}"
if [ "$run_setup" -eq 1 ]; then
    PANEBELL_CONFIG="$cfg" python3 -B "$root/panebell.py" setup "$@" --check-connection
else
    PANEBELL_CONFIG="$cfg" python3 -B "$root/panebell.py" connection >/dev/null
fi
mkdir -p "$dest" "$(dirname "$cfg")"
# Launch the staged app through its physical path, even under a symlinked TMPDIR.
dest=$(CDPATH= cd -- "$dest" && pwd -P)
stage=$(mktemp -d "$dest/.panebell-install.XXXXXX")
"$root/scripts/build.sh" "$stage"
"$stage/PaneBell.app/Contents/MacOS/PaneBell" --self-test
if [ "$run_setup" -eq 0 ] && [ ! -e "$cfg" ] && [ ! -e "$profile/connection.json" ]; then
    (umask 077; set -C; printf '%s\n' '{"sshHost":"","projects":[]}' > "$cfg")
fi
saved_backup=""
if [ -e "$dest/PaneBell.app" ]; then
    if [ -z "${PANEBELL_APPS_DIR:-}" ] && [ -d "$profile" ]; then
        bdir="$profile/backups/$(date -u +%Y%m%dT%H%M%SZ)-install"
        mkdir -p "$bdir"
        saved_backup="$bdir/previous-app.bundle_bak"
    else
        saved_backup="$stage/previous-app.bundle_bak"
    fi
    mv "$dest/PaneBell.app" "$saved_backup"
    printf 'Previous app saved at %s\n' "$saved_backup"
fi
if ! mv "$stage/PaneBell.app" "$dest/PaneBell.app"; then
    if [ -n "$saved_backup" ] && [ -e "$saved_backup" ]; then mv "$saved_backup" "$dest/PaneBell.app"; fi
    exit 1
fi
rmdir "$stage" 2>/dev/null || true
if [ "$run_setup" -eq 1 ]; then
    "$root/scripts/install-host.sh"
    PANEBELL_CONFIG="$cfg" python3 "$root/panebell.py" setup "$@"
fi
if [ -z "${PANEBELL_APPS_DIR:-}" ] && [ "$(uname -s)" = "Darwin" ] && [ -f "$HOME/Library/LaunchAgents/org.panebell.console.plist" ]; then
    /bin/launchctl kickstart -k "gui/$(id -u)/org.panebell.console" >/dev/null 2>&1 || true
fi
printf 'Installed %s/PaneBell.app\nSettings: %s\n' "$dest" "$cfg"
