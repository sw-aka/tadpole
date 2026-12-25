#!/bin/sh
# Unpack the unsigned Tadpole.app that the CI build job uploaded.
#
# The build job runs every build script and dependency, so its archive is not
# trusted: before the signing job imports the key, refuse any entry outside
# Tadpole.app/, any path with "." or ".." parts, and any symbolic link.
set -eu
ARCHIVE=${1:?Usage: ci-unpack-bundle.sh ARCHIVE DESTINATION}
DESTINATION=${2:?Usage: ci-unpack-bundle.sh ARCHIVE DESTINATION}
[ ! -e "$DESTINATION/Tadpole.app" ] || { echo "$DESTINATION/Tadpole.app already exists." >&2; exit 1; }
zipinfo -1 "$ARCHIVE" | while IFS= read -r ENTRY; do
    case "$ENTRY" in
        Tadpole.app/*) ;;
        *) echo "Unexpected archive entry: $ENTRY" >&2; exit 1 ;;
    esac
    case "/${ENTRY%/}/" in
        */../*|*/./*|*//*) echo "Unsafe archive path: $ENTRY" >&2; exit 1 ;;
    esac
done
# zipinfo's long listing starts each entry with its file mode; "l" is a link.
if zipinfo "$ARCHIVE" | grep -q '^l'; then
    echo "The archive contains a symbolic link." >&2
    exit 1
fi
# The names above come from the list at the end of the archive. ditto uses the
# ones next to each file, which can be others, so it writes to an empty folder
# and only a single Tadpole.app leaves it.
mkdir -p "$DESTINATION"
UNPACKED=$(mktemp -d "$DESTINATION/unpack.XXXXXX")
trap 'rm -rf "$UNPACKED"' EXIT
ditto -x -k "$ARCHIVE" "$UNPACKED"
if [ "$(ls -A "$UNPACKED")" != Tadpole.app ]; then
    echo "The archive holds more than Tadpole.app." >&2
    exit 1
fi
if [ -n "$(find "$UNPACKED/Tadpole.app" -type l)" ]; then
    echo "The unpacked bundle contains a symbolic link." >&2
    exit 1
fi
mv "$UNPACKED/Tadpole.app" "$DESTINATION/Tadpole.app"
