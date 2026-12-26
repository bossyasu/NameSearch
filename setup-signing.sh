#!/bin/zsh
# Create a self-signed code-signing certificate named "NameSearch Signing"
# in the login keychain, so NameSearch keeps folder-access grants across
# rebuilds. Run once:  zsh setup-signing.sh
set -euo pipefail

IDENTITY="NameSearch Signing"
if security find-identity -v -p codesigning | grep -q "$IDENTITY"; then
    echo "Already exists: $IDENTITY"
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
    -days 3650 -subj "/CN=$IDENTITY" \
    -addext "basicConstraints=critical,CA:true" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=codeSigning" 2>/dev/null

openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -out "$TMP/cert.p12" -passout pass:namesearch-temp

security import "$TMP/cert.p12" \
    -k "$HOME/Library/Keychains/login.keychain-db" \
    -P namesearch-temp -T /usr/bin/codesign

# Trust it for code signing (may ask for your password)
security add-trusted-cert -d -r trustRoot -p codeSign \
    -k "$HOME/Library/Keychains/login.keychain-db" "$TMP/cert.pem" || true

echo "Identities now:"
security find-identity -v -p codesigning
