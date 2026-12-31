#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="Erhai Face Local Signer"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"
if [[ ! -f "$KEYCHAIN" ]]; then
  KEYCHAIN="${HOME}/Library/Keychains/login.keychain"
fi

if security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -Fq "$CERT_NAME"; then
  echo "✓ 本机代码签名证书已存在且受信任: $CERT_NAME"
  exit 0
fi

TMP_DIR="$(mktemp -d)"
chmod 700 "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT

OPENSSL_CNF="$TMP_DIR/codesign.cnf"
cat > "$OPENSSL_CNF" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no

[ dn ]
CN = ${CERT_NAME}
O = Erhai Face Local

[ ext ]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF

echo "正在生成本机固定代码签名证书「${CERT_NAME}」（避免重编译后 TCC 辅助功能/摄像头/Keychain 反复弹窗）..."
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/key.pem" \
  -out "$TMP_DIR/cert.pem" \
  -days 3650 \
  -config "$OPENSSL_CNF" >/dev/null 2>&1

P12_PASS="$(openssl rand -hex 16)"
P12_EXTRA_FLAGS=(-certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1)
if openssl version 2>/dev/null | grep -qi '^OpenSSL 3'; then
  P12_EXTRA_FLAGS+=(-legacy)
fi
openssl pkcs12 -export \
  "${P12_EXTRA_FLAGS[@]}" \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.pem" \
  -out "$TMP_DIR/cert.p12" \
  -name "$CERT_NAME" \
  -passout "pass:${P12_PASS}" >/dev/null 2>&1

security import "$TMP_DIR/cert.p12" \
  -k "$KEYCHAIN" \
  -P "$P12_PASS" \
  -T /usr/bin/codesign >/dev/null

echo "正在将证书设为本机代码签名受信任（可能弹出一次系统密码/授权确认）..."
security add-trusted-cert -d -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem"

if security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -Fq "$CERT_NAME"; then
  echo "✓ 固定代码签名证书配置完成: $CERT_NAME"
  echo "  后续运行 make 与 make install-sudo 将自动使用该证书签名。"
else
  echo "提示：证书已导入 $KEYCHAIN；如未显示为有效签名身份，可在「钥匙串访问」中双击「${CERT_NAME}」将「代码签名」设为「始终信任」。"
fi
