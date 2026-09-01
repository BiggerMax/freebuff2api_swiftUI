#!/bin/sh
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PRODUCT_NAME="Freebuff2API"
CONFIGURATION="release"
BUILD_DIR="$ROOT_DIR/.build/$CONFIGURATION"
APP_DIR="$ROOT_DIR/dist/$PRODUCT_NAME.app"

cd "$ROOT_DIR"
swift build -c "$CONFIGURATION" --product "$PRODUCT_NAME"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BUILD_DIR/$PRODUCT_NAME" "$APP_DIR/Contents/MacOS/$PRODUCT_NAME"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
if [ -f "$ROOT_DIR/Resources/AppIcon.icns" ]; then
  cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi
chmod +x "$APP_DIR/Contents/MacOS/$PRODUCT_NAME"

# 签名身份优先级：显式 CODE_SIGN_IDENTITY > 本机已有的
# “Freebuff2API Local Code Signing” 自签名证书（稳定身份，避免每次
# 重建后钥匙串重新弹密码）。都没有则跳过签名。
SIGN_IDENTITY="${CODE_SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
  if security find-identity -p codesigning 2>/dev/null | grep -q "Freebuff2API Local Code Signing"; then
    SIGN_IDENTITY="Freebuff2API Local Code Signing"
  fi
fi

if [ -n "$SIGN_IDENTITY" ]; then
  codesign --force --options runtime --sign "$SIGN_IDENTITY" "$APP_DIR"
  echo "已签名：$SIGN_IDENTITY"
else
  echo "未找到签名身份，跳过签名（本地开发包仍可运行）。"
fi

echo "已生成：$APP_DIR"
