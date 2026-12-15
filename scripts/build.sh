#!/bin/bash
# 编译随声，生成 build/SuiSheng.app
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/SuiSheng.app
ARCH=$(uname -m)
MODCACHE=/tmp/suisheng-module-cache
mkdir -p build "$MODCACHE"
export CLANG_MODULE_CACHE_PATH="$MODCACHE"

if [ ! -f build/icons/AppIcon.icns ] || [ ! -f build/icons/MenuIconTemplate.tiff ] || [ scripts/make_icon.swift -nt build/icons/MenuIconTemplate.tiff ]; then
  echo "==> 生成图标"
  swift -module-cache-path "$MODCACHE" scripts/make_icon.swift build/icons
fi

echo "==> 编译 ($ARCH)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -swift-version 5 -O \
  -module-cache-path "$MODCACHE" \
  -target "$ARCH-apple-macos13.0" \
  -module-name SuiSheng \
  -framework Cocoa -framework InputMethodKit -framework Carbon \
  -framework AVFoundation -framework CoreAudio -framework AudioToolbox \
  -framework SwiftUI -framework ServiceManagement -lz \
  Sources/*.swift \
  -o "$APP/Contents/MacOS/SuiSheng"

cp Resources/Info.plist "$APP/Contents/Info.plist"
cp -R Resources/*.lproj "$APP/Contents/Resources/"
cp build/icons/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp build/icons/MenuIconTemplate.tiff "$APP/Contents/Resources/MenuIconTemplate.tiff"
cp suisheng.env.example "$APP/Contents/Resources/suisheng.env.example"

echo "==> 签名（本机临时签名）"
codesign --force --sign - "$APP"

echo "==> 完成：$APP"
