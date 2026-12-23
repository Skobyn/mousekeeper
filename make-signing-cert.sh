#!/bin/bash
# Creates the self-signed certificate that build.sh signs Mousekeeper with, so macOS recognises every
# build as the same app and keeps its permissions. Run once per Mac.
#
# The certificate is not made trusted for anything. The private key goes into the login keychain,
# marked non-exportable, and only Apple's codesign tool is allowed to use it.
# To undo: delete "Mousekeeper Local Signing" in Keychain Access.
set -euo pipefail
name="Mousekeeper Local Signing"

if security find-identity -p codesigning | grep -q "\"$name\""; then
  echo "“$name” already exists."
  exit
fi

umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -sha256 \
  -keyout "$work/key.pem" -out "$work/cert.pem" -config /dev/stdin <<CONFIG
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONFIG

# -x: the key cannot be exported again. -T: only codesign may use it.
security import "$work/key.pem" -k "$HOME/Library/Keychains/login.keychain-db" -x -T /usr/bin/codesign
security import "$work/cert.pem" -k "$HOME/Library/Keychains/login.keychain-db"
security find-identity -p codesigning | grep "\"$name\""
