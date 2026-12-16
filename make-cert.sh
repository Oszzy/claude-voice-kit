#!/bin/zsh
# One-time: create a local self-signed code-signing certificate "Claude Voice Local" in the login keychain,
# so rebuilds keep the same signature and macOS keeps Microphone/Accessibility/Screen Recording grants.
set -e
NAME="Claude Voice Local"
if security find-identity -p codesigning | grep -q "$NAME"; then echo "already exists"; exit 0; fi
T=$(mktemp -d); cd "$T"
cat > cfg <<CFG
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CFG
openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 -config cfg 2>/dev/null
PW=$(openssl rand -hex 12)
openssl pkcs12 -export -legacy -inkey key.pem -in cert.pem -out id.p12 -passout pass:$PW 2>/dev/null || openssl pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 -passout pass:$PW
security import id.p12 -k ~/Library/Keychains/login.keychain-db -P "$PW" -T /usr/bin/codesign
security add-trusted-cert -p codeSign -k ~/Library/Keychains/login.keychain-db cert.pem 2>/dev/null || true
rm -rf "$T"
security find-identity -p codesigning | grep "$NAME" && echo "done"
