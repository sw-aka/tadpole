#!/bin/sh
# Sign a packaged Tadpole.app: first the speech helper inside, then the app.
#
# TADPOLE_SIGN_IDENTITY is a code-signing identity (its SHA-1 hash or name),
# optionally in the keychain TADPOLE_SIGN_KEYCHAIN. Without it, ad-hoc signing.
set -eu
APP=${1:?Usage: sign-app.sh path/to/Tadpole.app}
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SIGN_IDENTITY=${TADPOLE_SIGN_IDENTITY:--}
sign() {
    if [ -n "${TADPOLE_SIGN_KEYCHAIN:-}" ]; then
        codesign --force --sign "$SIGN_IDENTITY" --keychain "$TADPOLE_SIGN_KEYCHAIN" --timestamp=none --options runtime "$@"
    else
        codesign --force --sign "$SIGN_IDENTITY" --timestamp=none --options runtime "$@"
    fi
}
sign --identifier com.alldeploy.tadpole.server "$APP/Contents/Helpers/tadpole-server"
sign --entitlements "$ROOT/app/packaging/Tadpole.entitlements" "$APP"
codesign --verify --deep --strict "$APP"
