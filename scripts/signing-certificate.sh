#!/bin/sh
# Print the SHA-1 of the certificate that signs every release, or stop. The
# file next to this script holds it: 40 hexadecimal digits, nothing else.
set -eu
FILE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/signing-certificate.sha1
if [ ! -f "$FILE" ]; then
    echo "scripts/signing-certificate.sha1 is missing, so nothing can be released yet. Make the signing certificate first, then commit its SHA-1 in that file." >&2
    exit 1
fi
SHA1=$(tr 'A-F' 'a-f' < "$FILE" | tr -d ' \n')
case "$SHA1" in *[!0-9a-f]*) SHA1= ;; esac
[ "${#SHA1}" -eq 40 ] || { echo "scripts/signing-certificate.sha1 must hold the signing certificate's SHA-1 (40 hexadecimal digits)." >&2; exit 1; }
echo "$SHA1"
