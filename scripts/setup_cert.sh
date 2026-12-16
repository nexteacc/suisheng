#!/bin/bash
# 在本机登录钥匙串生成并信任固定的本地代码签名证书 "SuiSheng Local Signer"
# 作用：让以后每次重新编译安装 SuiSheng.app 都保持同一签名身份，macOS 不会再重置麦克风和辅助功能权限。
set -euo pipefail

CERT_NAME="SuiSheng Local Signer"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "$CERT_NAME"; then
  echo "==> 本机固定签名证书已存在：$CERT_NAME"
  exit 0
fi

TMP_DIR=$(mktemp -d /tmp/suisheng-cert.XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/openssl.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = codesign_ext
prompt = no

[ dn ]
CN = $CERT_NAME
O = SuiSheng Local Dev

[ codesign_ext ]
basicConstraints = critical,CA:TRUE
keyUsage = critical,digitalSignature,keyCertSign
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF

echo "==> 生成 10 年期本地代码签名证书 ($CERT_NAME)"
# 使用系统自带 /usr/bin/openssl (LibreSSL)，确保导出的 PKCS12 100% 兼容 macOS 钥匙串
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/key.pem" \
  -out "$TMP_DIR/cert.crt" \
  -days 3650 \
  -config "$TMP_DIR/openssl.cnf" 2>/dev/null

/usr/bin/openssl pkcs12 -export \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.crt" \
  -name "$CERT_NAME" \
  -passout pass:suisheng \
  -out "$TMP_DIR/cert.p12" 2>/dev/null

echo "==> 导入登录钥匙串"
security import "$TMP_DIR/cert.p12" \
  -k "$KEYCHAIN" \
  -P "suisheng" \
  -T /usr/bin/codesign \
  -T /usr/bin/security >/dev/null

echo "==> 设置为本机受信任的代码签名证书（系统会弹出一次 Touch ID / 密码确认框）"
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.crt"

echo "==> 校验可用签名身份："
security find-identity -v -p codesigning "$KEYCHAIN" | grep "$CERT_NAME"
echo "==> 完成！之后运行 ./scripts/build.sh 将自动使用固定证书签名。"
