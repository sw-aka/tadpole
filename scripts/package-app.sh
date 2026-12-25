#!/bin/sh
# Build dist/Tadpole.app: the app, its speech helper, the icon and the licenses.
#
# Needs Xcode with the macOS 26 SDK or later, stable Rust through rustup, and
# cmake. Everything it downloads or builds stays in .build/ and dist/.
#
#   TADPOLE_VERSION             version of the app, 0.0.0-dev without it
#   TADPOLE_RELEASE_REPOSITORY  OWNER/NAME on GitHub that this build updates
#                               itself from; without it, it never looks
#   TADPOLE_SIGN_IDENTITY, TADPOLE_SIGN_KEYCHAIN  see scripts/sign-app.sh
#   TADPOLE_CARGO_HOME          another folder for downloaded crates
#   TADPOLE_SWIFT_FLAGS         extra flags for "swift build", such as
#                               --disable-sandbox when already in a sandbox
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$ROOT"
fail() { echo "$1" >&2; exit 1; }

TADPOLE_VERSION=${TADPOLE_VERSION:-0.0.0-dev}
# grep reads lines, so a second line would slip past the pattern.
case "$TADPOLE_VERSION" in *[!0-9.dev-]*) fail "Invalid TADPOLE_VERSION: $TADPOLE_VERSION" ;; esac
printf '%s\n' "$TADPOLE_VERSION" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+(-dev)?' || fail "Invalid TADPOLE_VERSION: $TADPOLE_VERSION"
# CFBundleVersion takes only numbers and periods.
BUNDLE_VERSION=${TADPOLE_VERSION%-dev}
export TADPOLE_VERSION
REPOSITORY=${TADPOLE_RELEASE_REPOSITORY:-}
if [ -n "$REPOSITORY" ]; then
    case "$REPOSITORY" in *[!A-Za-z0-9._/-]*) fail "Invalid TADPOLE_RELEASE_REPOSITORY: $REPOSITORY" ;; esac
    printf '%s\n' "$REPOSITORY" | grep -Eqx '[A-Za-z0-9-]+/[A-Za-z0-9._-]+' || fail "Invalid TADPOLE_RELEASE_REPOSITORY: $REPOSITORY"
fi

[ "$(uname -m)" = arm64 ] || fail "Tadpole is built on a Mac with Apple Silicon."
command -v cargo >/dev/null || fail "Rust is missing. Install it from https://rustup.rs."
command -v cmake >/dev/null || fail "cmake is missing. Install it, for example with: brew install cmake"
SDK_PATH=$(xcrun --sdk macosx --show-sdk-path) || fail "Xcode is missing."
SDK_VERSION=$(xcrun --sdk macosx --show-sdk-version)
[ "${SDK_VERSION%%.*}" -ge 26 ] || fail "Xcode with the macOS 26 SDK or later is needed; this one has $SDK_VERSION."
MINIMUM_OS=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' app/packaging/Info.plist)

export CARGO_HOME="${TADPOLE_CARGO_HOME:-$ROOT/.build/cargo}"
export CARGO_TARGET_DIR="$ROOT/.build/rust"
mkdir -p "$CARGO_HOME"
CARGO_HOME=$(CDPATH= cd -- "$CARGO_HOME" && pwd -P)
# The C compiler flags below are split at spaces.
case "$ROOT$CARGO_HOME" in *[[:space:]]*) fail "Move the source to a folder without spaces in its path: $ROOT" ;; esac

# Compilers write source paths into programs, for messages and debuggers. These
# flags replace the folders of this Mac, and verify-binaries.py checks that none is
# left. The last match wins in rustc and clang, so the home folder comes first.
MAPS="$HOME=/home $ROOT=/tadpole $CARGO_HOME=/cargo"
C_MAPS=
RUST_MAPS=
SWIFT_MAPS=
UNIT=$(printf '\037')
for MAP in $MAPS; do
    C_MAPS="$C_MAPS -ffile-prefix-map=$MAP"
    RUST_MAPS="$RUST_MAPS${RUST_MAPS:+$UNIT}--remap-path-prefix=$MAP"
    SWIFT_MAPS="-Xswiftc -file-prefix-map -Xswiftc $MAP $SWIFT_MAPS"
done

echo "Building the speech helper"
RUST_TARGET=aarch64-apple-darwin
# Rust's own strip damages programs with this deployment target: macOS refuses
# them with "mis-aligned LINKEDIT string pool". Xcode's strip below does not.
CARGO_PROFILE_RELEASE_STRIP=none MACOSX_DEPLOYMENT_TARGET="$MINIMUM_OS" CARGO_ENCODED_RUSTFLAGS="$RUST_MAPS" \
    CFLAGS="$C_MAPS" CXXFLAGS="$C_MAPS" OBJCFLAGS="$C_MAPS" OBJCXXFLAGS="$C_MAPS" ASMFLAGS="$C_MAPS" \
    cargo +stable build --locked --release --target "$RUST_TARGET" --bin tadpole-server --manifest-path server/Cargo.toml

echo "Building the app"
# SwiftPM can stamp the deployment target as the linked SDK version. AppKit then
# falls back to the look of older systems. So name the SDK explicitly.
# shellcheck disable=SC2086 # The flags are lists.
swift_build() {
    swift build --package-path app --scratch-path .build/swift --cache-path .build/swift-cache -c release --arch arm64 \
        --product Tadpole -debug-info-format none --sdk "$SDK_PATH" $SWIFT_MAPS \
        -Xlinker -platform_version -Xlinker macos -Xlinker "$MINIMUM_OS" -Xlinker "$SDK_VERSION" \
        ${TADPOLE_SWIFT_FLAGS:-} "$@"
}
swift_build
SWIFT_BIN=$(swift_build --show-bin-path)

# Only a complete, signed and checked app replaces the one in dist/.
APP="$ROOT/.build/package/Tadpole.app"
CONTENTS="$APP/Contents"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Helpers" "$CONTENTS/Resources"
# strip removes the debugger's symbols, which hold more paths.
strip -S -x -o "$CONTENTS/MacOS/Tadpole" "$SWIFT_BIN/Tadpole" 2>/dev/null
strip -S -x -o "$CONTENTS/Helpers/tadpole-server" "$CARGO_TARGET_DIR/$RUST_TARGET/release/tadpole-server" 2>/dev/null
chmod 755 "$CONTENTS/MacOS/Tadpole" "$CONTENTS/Helpers/tadpole-server"
cp app/packaging/Info.plist "$CONTENTS/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $TADPOLE_VERSION" \
    -c "Set :CFBundleVersion $BUNDLE_VERSION" "$CONTENTS/Info.plist"
if [ -n "$REPOSITORY" ]; then
    /usr/libexec/PlistBuddy -c "Add :TadpoleReleaseRepository string $REPOSITORY" "$CONTENTS/Info.plist"
fi
cp app/packaging/icon/AppIcon.icns LICENSE NOTICE "$CONTENTS/Resources/"
cp -R app/packaging/en.lproj "$CONTENTS/Resources/"
plutil -lint -s "$CONTENTS/Info.plist" "$CONTENTS/Resources/en.lproj/InfoPlist.strings"
python3 scripts/make-notices.py "$RUST_TARGET" "$CONTENTS/Resources/Notices.txt"

# Signed with TADPOLE_SIGN_IDENTITY when it is set, otherwise ad-hoc.
sh scripts/sign-app.sh "$APP"
python3 scripts/verify-binaries.py "$APP" "$MINIMUM_OS" "$SDK_VERSION" "$HOME" "$ROOT" "$CARGO_HOME"
mkdir -p dist
rm -rf dist/Tadpole.app
mv "$APP" dist/Tadpole.app
echo "Built $ROOT/dist/Tadpole.app ($TADPOLE_VERSION)"
