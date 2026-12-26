#!/bin/bash
# Creates a trusted local self-signed "Moonwalk Dev" code-signing certificate in the user's login keychain.
# Rebuilding moonwalk.app with a persistent certificate keeps Accessibility, Screen Recording, and Input Monitoring
# permissions intact across local builds instead of re-prompting on every ad-hoc rebuild.
#
# Usage:
#   client/setup-dev-cert.sh          # Create & trust "Moonwalk Dev" in ~/Library/Keychains/login.keychain-db
#   client/setup-dev-cert.sh --check  # Check whether "Moonwalk Dev" is already available (read-only)
#   client/setup-dev-cert.sh --help   # Show usage
#
# This script is non-destructive and idempotent: it never deletes or overwrites an existing certificate,
# and is never run automatically during builds.
set -euo pipefail

CERT_NAME="${MOONWALK_DEV_CERT_NAME:-Moonwalk Dev}"
KEYCHAIN="${MOONWALK_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--check | --help]

Creates a local self-signed code-signing certificate named "$CERT_NAME" in your
login keychain ($KEYCHAIN) and marks it trusted for code signing.
Once installed, client/build-app.sh auto-detects "$CERT_NAME" automatically.

Options:
  --check   Exit 0 if "$CERT_NAME" is already installed and valid, 1 otherwise (no changes).
  --help    Show this message.
EOF
}

has_identity() {
  security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null \
    | grep -v 'CSSMERR_\|REVOKED' \
    | grep -Fq "\"$CERT_NAME\""
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
  --check)
    if has_identity; then
      echo "Code-signing identity \"$CERT_NAME\" is installed and valid in $KEYCHAIN."
      exit 0
    else
      echo "Code-signing identity \"$CERT_NAME\" was not found in $KEYCHAIN."
      exit 1
    fi
    ;;
  "")
    ;;
  *)
    echo "Unknown option: $1" >&2
    usage >&2
    exit 2
    ;;
esac

if [ ! -f "$KEYCHAIN" ]; then
  echo "Login keychain not found at $KEYCHAIN." >&2
  exit 1
fi

if has_identity; then
  echo "Code-signing identity \"$CERT_NAME\" already exists in $KEYCHAIN; nothing to do."
  echo "Run client/build-app.sh to build and sign moonwalk.app with \"$CERT_NAME\"."
  exit 0
fi

# Use macOS's built-in openssl (/usr/bin/openssl) so PKCS#12 output is natively accepted by security import.
OPENSSL=/usr/bin/openssl
if [ ! -x "$OPENSSL" ]; then
  OPENSSL=$(command -v openssl)
fi

TMP=$(mktemp -d)
chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_codesign
prompt = no

[dn]
CN = $CERT_NAME

[v3_codesign]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

echo "Generating local self-signed code-signing certificate \"$CERT_NAME\"..."
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP/cert.key" \
  -out "$TMP/cert.crt" \
  -days 3650 \
  -config "$TMP/cert.cnf" 2>/dev/null

PASS=$("$OPENSSL" rand -hex 16)
"$OPENSSL" pkcs12 -export \
  -inkey "$TMP/cert.key" \
  -in "$TMP/cert.crt" \
  -out "$TMP/cert.p12" \
  -name "$CERT_NAME" \
  -passout "pass:$PASS"

echo "Importing \"$CERT_NAME\" into $KEYCHAIN..."
security import "$TMP/cert.p12" \
  -k "$KEYCHAIN" \
  -P "$PASS" \
  -T /usr/bin/codesign >/dev/null

echo "Setting code-signing trust for \"$CERT_NAME\" (macOS may prompt for your login password)..."
security add-trusted-cert -p codeSign -k "$KEYCHAIN" "$TMP/cert.crt"

if has_identity; then
  echo "Success: \"$CERT_NAME\" is installed and trusted for code signing."
  echo "client/build-app.sh will now auto-detect and sign moonwalk.app with \"$CERT_NAME\"."
else
  echo "Imported \"$CERT_NAME\", but it was not yet reported as a valid codesigning identity." >&2
  echo "Open Keychain Access -> login -> Certificates -> \"$CERT_NAME\" and set Trust -> Code Signing -> Always Trust." >&2
  exit 1
fi
