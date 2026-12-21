#!/bin/bash
# 编译随声，生成 build/SuiSheng.app
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/SuiSheng.app
ARCH=$(uname -m)
MODCACHE=/tmp/suisheng-module-cache
mkdir -p build "$MODCACHE"
export CLANG_MODULE_CACHE_PATH="$MODCACHE"

if [ ! -f build/icons/AppIcon.icns ] || [ ! -f build/icons/MenuIconTemplate.pdf ] || [ scripts/make_icon.swift -nt build/icons/MenuIconTemplate.pdf ]; then
  echo "==> 生成图标"
  swift -module-cache-path "$MODCACHE" scripts/make_icon.swift build/icons
fi

SPEEX_DIR=third_party/speexdsp
SPEEX_LIB=build/speexdsp/libspeexdsp_aec.a
if [ ! -f "$SPEEX_LIB" ]; then
  echo "==> 编译 SpeexDSP AEC ($ARCH)"
  mkdir -p build/speexdsp
  for f in mdf preprocess fftwrap filterbank kiss_fft kiss_fftr; do
    clang -O3 -arch "$ARCH" -mmacosx-version-min=13.0 \
      -DFLOATING_POINT -DUSE_KISS_FFT -DEXPORT= \
      -I"$SPEEX_DIR/include" -I"$SPEEX_DIR/src" \
      -c "$SPEEX_DIR/src/$f.c" -o "build/speexdsp/$f.o"
  done
  ar rcs "$SPEEX_LIB" build/speexdsp/*.o
fi

echo "==> 编译 ($ARCH)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun clang -fobjc-arc -fobjc-exceptions -target "$ARCH-apple-macos13.0" \
  -isysroot "$(xcrun --sdk macosx --show-sdk-path)" \
  -c Sources/AudioTap.m -o build/AudioTap.o

swiftc -swift-version 5 -O -whole-module-optimization \
  -module-cache-path "$MODCACHE" \
  -target "$ARCH-apple-macos13.0" \
  -module-name SuiSheng \
  -import-objc-header Sources/SuiSheng-Bridging-Header.h \
  -I "$SPEEX_DIR/include" \
  -framework Cocoa -framework InputMethodKit -framework Carbon \
  -framework AVFoundation -framework CoreAudio -framework AudioToolbox -framework Accelerate \
  -framework SwiftUI -framework ServiceManagement -lz \
  "$SPEEX_LIB" \
  Sources/*.swift build/AudioTap.o \
  -o "$APP/Contents/MacOS/SuiSheng"

cp Resources/Info.plist "$APP/Contents/Info.plist"
cp -R Resources/*.lproj "$APP/Contents/Resources/"
cp build/icons/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp build/icons/MenuIconTemplate.pdf "$APP/Contents/Resources/MenuIconTemplate.pdf"
cp suisheng.env.example "$APP/Contents/Resources/suisheng.env.example"

CERT_NAME="SuiSheng Local Signer"
SIGN_ID="-"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$CERT_NAME"; then
  SIGN_ID="$CERT_NAME"
fi
echo "==> 签名 ($SIGN_ID)"
codesign --force --sign "$SIGN_ID" "$APP"

echo "==> 完成：$APP"
