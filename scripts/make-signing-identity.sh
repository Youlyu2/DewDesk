#!/bin/bash
# One-time: creates a self-signed "Dewdesk Local Signing" code signing
# certificate in the login keychain so every build is signed the same way and
# macOS keeps the privacy permissions you granted. macOS asks for your login
# password once, to trust the certificate for code signing. Nothing leaves this Mac.
set -euo pipefail
NAME="Dewdesk Local Signing"
if security find-identity -v -p codesigning 2>/dev/null | grep -qF "\"$NAME\""; then echo "Already set up: $NAME"; exit 0; fi
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
cd "$WORK"; umask 077
cat > cert.cnf <<CNF
[ req ]
distinguished_name = dn
prompt = no
x509_extensions = ext
[ dn ]
CN = $NAME
[ ext ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 -config cert.cnf 2>/dev/null
PASS="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey key.pem -in cert.pem -name "$NAME" -out cert.p12 -passout "pass:$PASS"
security import cert.p12 -k "$HOME/Library/Keychains/login.keychain-db" -P "$PASS" -T /usr/bin/codesign
security add-trusted-cert -r trustRoot -p codeSign -k "$HOME/Library/Keychains/login.keychain-db" cert.pem
security find-identity -v -p codesigning | grep -F "\"$NAME\""
