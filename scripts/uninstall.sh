#!/bin/bash
# Removes Hyperspace and everything the install made: the app, its login item, its two permissions,
# its settings, its signing identity.
set -uo pipefail

APP_NAME="Hyperspace"
BUNDLE_ID="com.maximusregent.hyperspace"
KEYCHAIN="$HOME/Library/Keychains/hyperspace-signing.keychain-db"

for candidate in "/Applications/$APP_NAME.app" "$HOME/Applications/$APP_NAME.app"; do
    [ -d "$candidate" ] || continue
    # Only the app can take itself out of the login items, so ask it before it is deleted.
    "$candidate/Contents/MacOS/$APP_NAME" --unregister-login-item >/dev/null 2>&1 || true
done

osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
pkill -x "$APP_NAME" >/dev/null 2>&1 || true
sleep 1

# macOS can only do this while it still knows the app, so before the app is deleted.
tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
tccutil reset ScreenCapture "$BUNDLE_ID" >/dev/null 2>&1 || true

remaining=()
for candidate in "/Applications/$APP_NAME.app" "$HOME/Applications/$APP_NAME.app"; do
    rm -rf "$candidate" 2>/dev/null
    [ -e "$candidate" ] && remaining+=("$candidate")
done
defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true

if [ -f "$KEYCHAIN" ]; then
    security delete-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
fi
rm -rf "$HOME/.config/hyperspace"

if [ ${#remaining[@]} -gt 0 ]; then
    printf 'Could not remove %s. Delete it in the Finder, or run this script again with sudo.\n' "${remaining[@]}" >&2
    exit 1
fi
echo "Hyperspace is removed. The source folder is left as it is."
