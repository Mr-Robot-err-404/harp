#!/usr/bin/env sh
set -e

NAME="harp-local-signing"
KC="$HOME/Library/Keychains/harp-signing.keychain-db"
PASS="harp"

if [ -f "$KC" ] && security find-certificate -c "$NAME" "$KC" >/dev/null 2>&1; then
	echo "[signing] $NAME already present in $KC"
	exit 0
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

cat >"$TMP/cfg" <<EOF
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
EOF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
	-keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cfg" 2>/dev/null
openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
	-out "$TMP/id.p12" -passout pass:$PASS 2>/dev/null ||
	openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
		-out "$TMP/id.p12" -passout pass:$PASS

[ -f "$KC" ] || security create-keychain -p "$PASS" "$KC"
security set-keychain-settings "$KC"
security unlock-keychain -p "$PASS" "$KC"
security import "$TMP/id.p12" -k "$KC" -P "$PASS" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k "$PASS" "$KC" >/dev/null

if ! security list-keychains -d user | grep -q "harp-signing"; then
	security list-keychains -d user -s $(security list-keychains -d user | tr -d '"') "$KC"
fi

echo "[signing] created $NAME in $KC"
echo "[signing] new certificate :: re-grant Accessibility to /usr/local/bin/harp once"
