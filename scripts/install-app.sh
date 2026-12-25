#!/bin/sh
# Put a built Tadpole.app into an applications folder, replacing an older one.
#
#   install-app.sh dist/Tadpole.app /Applications
#
# The new app is copied and checked next to the old one first; if anything goes
# wrong, the old one stays or comes back. It never quits a running Tadpole.
set -eu
APP=${1:?Usage: install-app.sh path/to/Tadpole.app FOLDER}
FOLDER=${2:?Usage: install-app.sh path/to/Tadpole.app FOLDER}
fail() { echo "$1" >&2; exit 1; }
identifier() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null; }
[ -d "$APP" ] || fail "$APP does not exist. Run make app first."
codesign --verify --deep --strict "$APP"
mkdir -p "$FOLDER"
FOLDER=$(CDPATH= cd -- "$FOLDER" && pwd -P)
[ -w "$FOLDER" ] || fail "You may not write to $FOLDER. Use: make install APPLICATIONS=~/Applications"
TARGET="$FOLDER/Tadpole.app"
if [ -e "$TARGET" ] || [ -L "$TARGET" ]; then
    [ ! -L "$TARGET" ] && [ "$(identifier "$TARGET")" = "$(identifier "$APP")" ] || fail "$TARGET is something else. Nothing was changed."
    # Full paths of the running programs; only this very copy counts.
    if ps -Axww -o comm= 2>/dev/null | grep -Fxq "$TARGET/Contents/MacOS/Tadpole"; then
        fail "Tadpole is running. Quit it from its menu, then try again."
    fi
fi
WORK=$(mktemp -d "$FOLDER/.Tadpole.install.XXXXXX")
cleanup() {
    CODE=$?
    trap - EXIT
    if [ -d "$WORK/old.app" ] && [ "$CODE" -ne 0 ]; then
        if [ -d "$TARGET" ]; then mv "$TARGET" "$WORK/failed.app"; fi
        mv "$WORK/old.app" "$TARGET" || { echo "The earlier version is in $WORK/old.app." >&2; exit "$CODE"; }
        echo "The earlier version is back in place." >&2
    fi
    rm -rf "$WORK"
    exit "$CODE"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
ditto "$APP" "$WORK/new.app"
codesign --verify --deep --strict "$WORK/new.app"
if [ -d "$TARGET" ]; then mv "$TARGET" "$WORK/old.app"; fi
mv "$WORK/new.app" "$TARGET"
codesign --verify --deep --strict "$TARGET"
echo "Installed $TARGET"
