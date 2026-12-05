#!/bin/bash
# One-time setup, run on your Mac:  bash make_signing_cert.sh
# Makes a private signing certificate for MyBrowser. With it, macOS keeps trusting the app
# after updates, so the "MyBrowser wants to use your confidential information" Keychain
# prompts stop coming back after every update.
# The certificate never leaves your Mac except as a GitHub secret in your own repo.
set -e
REPO="profitglen/mywebbrowser"
DIR="$(mktemp -d)"
cd "$DIR"

cat > openssl.cnf <<CNF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=MyBrowser Local Signing
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CNF

openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 36500 -config openssl.cnf 2>/dev/null
openssl pkcs12 -export -inkey key.pem -in cert.pem -out sign.p12 -name "MyBrowser Local Signing" -passout pass:mybrowser-signing
base64 < sign.p12 | tr -d '\n' > sign.b64

if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    gh secret set SIGNING_CERT_P12 --repo "$REPO" < sign.b64
    echo "Done. The secret SIGNING_CERT_P12 was saved to $REPO."
else
    pbcopy < sign.b64
    echo "The certificate is copied to your clipboard."
    echo "Now open: https://github.com/$REPO/settings/secrets/actions/new"
    echo "  Name:   SIGNING_CERT_P12"
    echo "  Secret: paste (Cmd+V), then click Add secret."
fi
rm -rf "$DIR"
echo "Next release will be signed with it. After installing that update, choose Always Allow once more and it will stick."
