#!/bin/bash
# Builds Hyperspace and packages it as build/Hyperspace.app, signed with your local identity.
#
#   scripts/bundle.sh               for this Mac only
#   scripts/bundle.sh --universal   for Apple silicon and Intel
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="Hyperspace"
BUNDLE_ID="com.maximusregent.hyperspace"
BUILD_ARGS=(-c release)
if [ "${1:-}" = "--universal" ]; then
    BUILD_ARGS+=(--arch arm64 --arch x86_64)
fi

swift build "${BUILD_ARGS[@]}"

APP="build/$APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build "${BUILD_ARGS[@]}" --show-bin-path)/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# macOS ties the Accessibility and Screen Recording grants to the signature.
# With the identity from scripts/setup-signing.sh the grants survive a rebuild.
IDENTITY="Hyperspace Local Signing"
KEYCHAIN="$HOME/Library/Keychains/hyperspace-signing.keychain-db"
SECRET_FILE="$HOME/.config/hyperspace/signing-keychain-password"

if [ -f "$KEYCHAIN" ] && [ -f "$SECRET_FILE" ]; then
    # On stdin, so the password is not in the arguments of a process.
    printf 'unlock-keychain -p "%s" "%s"\n' "$(cat "$SECRET_FILE")" "$KEYCHAIN" | security -i >/dev/null
    codesign --force --options runtime --timestamp=none --sign "$IDENTITY" --keychain "$KEYCHAIN" \
        --identifier "$BUNDLE_ID" "$APP"
else
    echo "No local signing identity (run scripts/setup-signing.sh). Using an ad-hoc signature:"
    echo "each new build must be allowed again in System Settings."
    codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
fi
codesign --verify --strict "$APP"

echo "Built $APP"
