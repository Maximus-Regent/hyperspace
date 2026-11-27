#!/bin/bash
# Builds Hyperspace from this folder, signs it with your local identity, and installs it.
#
#   scripts/install.sh
#
# Run it again after a change or after `git pull upstream main` to update.
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="Hyperspace"
BUNDLE_ID="com.maximusregent.hyperspace"

say() { printf '\n\033[1m%s\033[0m\n' "$1"; }
fail() { printf '\n%s\n' "$1" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || fail "Hyperspace is a macOS app."
major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$major" -ge 14 ] || fail "Hyperspace needs macOS 14 or newer."
command -v swift >/dev/null 2>&1 || fail "Install the Xcode Command Line Tools first: xcode-select --install"

# The original app and this one would both take the swipe.
if pgrep -x Interspace >/dev/null 2>&1; then
    say "Quitting Interspace, so the two apps do not both take the swipe"
    osascript -e 'tell application id "com.cnrad.interspace" to quit' >/dev/null 2>&1 || pkill -x Interspace || true
fi

say "Signing identity (one time)"
./scripts/setup-signing.sh

say "Building"
./scripts/bundle.sh

DESTINATION="/Applications"
if [ ! -w "$DESTINATION" ]; then
    DESTINATION="$HOME/Applications"
    mkdir -p "$DESTINATION"
fi
TARGET="$DESTINATION/$APP_NAME.app"

say "Installing to $TARGET"
osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
pkill -x "$APP_NAME" >/dev/null 2>&1 || true
sleep 1
rm -rf "$TARGET"
ditto "build/$APP_NAME.app" "$TARGET"

open "$TARGET"

say "Hyperspace is installed and open."
cat <<MSG
Allow it in System Settings > Privacy & Security, in two places:

  1. Accessibility
  2. Screen & System Audio Recording

The settings window shows both and has a Relaunch button for when you are done.
MSG
