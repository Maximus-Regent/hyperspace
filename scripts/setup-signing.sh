#!/bin/bash
# Creates a local self-signed code signing identity for Hyperspace, one time.
#
# macOS ties the Accessibility and Screen Recording grants to the signature of the app.
# With a stable identity the grants stay valid after a rebuild.
#
# The identity lives in its own keychain, so the login keychain is not changed
# and codesign never shows a password prompt.
#
# An existing identity is never replaced: if it cannot be used, the script stops and says why.
# Replacing it would change the signature, and every permission would have to be given again.
set -euo pipefail

IDENTITY="Hyperspace Local Signing"
KEYCHAIN="$HOME/Library/Keychains/hyperspace-signing.keychain-db"
SECRET_DIR="$HOME/.config/hyperspace"
SECRET_FILE="$SECRET_DIR/signing-keychain-password"
OPENSSL=/usr/bin/openssl # LibreSSL: writes a PKCS#12 file that `security import` can read

fail() { printf '%s\n' "$1" >&2; exit 1; }

# Runs one `security` command with the password in it. The command goes in on stdin, so the password is
# never in the arguments of a process, where `ps` shows it to every user.
security_with_password() {
    printf '%s\n' "$1" | security -i >/dev/null
}

if [ -f "$KEYCHAIN" ]; then
    [ -f "$SECRET_FILE" ] || fail "The signing keychain exists but its password file ($SECRET_FILE) is missing.
Nothing was changed. To start over: security delete-keychain \"$KEYCHAIN\", then run this again
(Hyperspace then needs its two permissions again)."
    security_with_password "unlock-keychain -p \"$(cat "$SECRET_FILE")\" \"$KEYCHAIN\"" ||
        fail "The signing keychain could not be unlocked with the saved password. Nothing was changed."
    security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "\"$IDENTITY\"" ||
        fail "The signing keychain has no \"$IDENTITY\" identity. Nothing was changed."
    echo "Signing identity already exists."
    exit 0
fi

umask 077
mkdir -p "$SECRET_DIR"
PASSWORD="$("$OPENSSL" rand -hex 24)"
export PASSWORD

WORK="$(mktemp -d)"
CREATED=false
cleanup() {
    rm -rf "$WORK"
    # A keychain this run started and did not finish is removed again. One that was there before is not:
    # this point is reached only when there was none.
    if [ "$CREATED" = false ] && [ -f "$KEYCHAIN" ]; then
        security delete-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

cat > "$WORK/cert.conf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $IDENTITY
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -config "$WORK/cert.conf" 2>/dev/null
"$OPENSSL" pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
    -name "$IDENTITY" -out "$WORK/identity.p12" -passout env:PASSWORD

security_with_password "create-keychain -p \"$PASSWORD\" \"$KEYCHAIN\""
security set-keychain-settings "$KEYCHAIN" # no auto-lock timeout
security_with_password "unlock-keychain -p \"$PASSWORD\" \"$KEYCHAIN\""
security_with_password "import \"$WORK/identity.p12\" -k \"$KEYCHAIN\" -P \"$PASSWORD\" -T /usr/bin/codesign"
# Lets codesign use the key with no prompt.
security_with_password "set-key-partition-list -S apple-tool:,apple: -s -k \"$PASSWORD\" \"$KEYCHAIN\""
security find-identity -p codesigning "$KEYCHAIN" | grep -q "\"$IDENTITY\"" ||
    fail "The new identity is not usable for code signing."

# Only now, when the keychain works, is its password saved.
printf '%s' "$PASSWORD" > "$SECRET_FILE.new"
mv -f "$SECRET_FILE.new" "$SECRET_FILE"
CREATED=true

echo "Created signing identity \"$IDENTITY\" in $KEYCHAIN"
