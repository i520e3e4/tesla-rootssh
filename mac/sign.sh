#!/bin/sh
# 用一把「持久化」的自签名证书给 .app 签名。
#
# 为什么不能用 ad-hoc（-sign -）：
# ad-hoc 签名的 designated requirement 是 cdhash H"..."，任何一次重新构建都会变。
# macOS 的 TCC（完全磁盘访问）按 DR 匹配授权，所以每次更新都会让用户的授权失效，
# 表现为「隐私设置里明明勾着 RootSSH，却仍报 Operation not permitted」。
# 改用证书签名后，DR 变成 identifier "com.yg.teslarootssh" and certificate root = H"..."，
# 只要证书不变，跨版本更新都复用同一份授权。
#
# 证书私钥持久化在 ~/Library/Application Support/TeslaRootSSH/signing/，
# 只生成一次，之后重复使用。
#
# 用法: ./sign.sh /path/to/App.app
set -e
APP="${1:?用法: sign.sh App.app}"

CERT_CN="Tesla RootSSH Local Signing"
SIGN_DIR="$HOME/Library/Application Support/TeslaRootSSH/signing"
KEYCHAIN="$SIGN_DIR/sign.keychain"
KCPASS="tesla-rootssh-signing"
P12="$SIGN_DIR/sign.p12"

mkdir -p "$SIGN_DIR"

# 1) 首次运行才生成证书（私钥与证书都留在 SIGN_DIR，不再重建）
if [ ! -f "$P12" ]; then
    echo "  · 首次生成签名证书（仅此一次）..."
    cat > "$SIGN_DIR/req.cnf" <<EOF
[req]
distinguished_name=dn
x509_extensions=v3
prompt=no
[dn]
CN=$CERT_CN
O=Tesla RootSSH
C=US
[v3]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
    openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -keyout "$SIGN_DIR/key.pem" -out "$SIGN_DIR/cert.pem" \
        -config "$SIGN_DIR/req.cnf" 2>/dev/null
    /usr/bin/openssl pkcs12 -export -inkey "$SIGN_DIR/key.pem" -in "$SIGN_DIR/cert.pem" \
        -out "$P12" -passout pass:"$KCPASS" -name "$CERT_CN" 2>/dev/null
    chmod 600 "$SIGN_DIR/key.pem" "$P12"
else
    echo "  · 复用已有签名证书"
fi

# 2) 临时 keychain（每次重建，但导入的是同一把证书）
security delete-keychain "$KEYCHAIN" 2>/dev/null || true
security create-keychain -p "$KCPASS" "$KEYCHAIN"
security set-keychain-settings -lut 21600 "$KEYCHAIN"
security unlock-keychain -p "$KCPASS" "$KEYCHAIN"
security import "$P12" -k "$KEYCHAIN" -P "$KCPASS" \
    -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1
security set-key-partition-list -S apple-tool:,apple:,codesign: \
    -s -k "$KCPASS" "$KEYCHAIN" >/dev/null 2>&1

# 3) codesign 要能在 search list 里找到私钥
ORIG=$(security list-keychains -d user | tr -d ' "')
security list-keychains -d user -s "$KEYCHAIN" $ORIG

# 4) 签名（--deep 会连带签嵌套内容）
codesign --force --deep --sign "$CERT_CN" --timestamp=none "$APP"

# 5) 恢复 search list
security list-keychains -d user -s $ORIG
