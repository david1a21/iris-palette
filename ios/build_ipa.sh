#!/usr/bin/env bash
# ============================================================
#  Iris 调色盘 · iOS 打包（无需签名）
#  需要：macOS + Xcode（Command Line Tools 即可，提供 iphoneos SDK）
#  用法：bash build_ipa.sh            产出未签名 ipa
#        bash build_ipa.sh --adhoc    额外做一次 ad-hoc 签名（越狱 / TrollStore 用）
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="IrisPalette"
# 版本号从 Info.plist 自动解析，不再手改
VERSION="$(grep -A1 'CFBundleShortVersionString' Resources/Info.plist | grep -o '<string>[^<]*' | head -1 | sed 's/<string>//')"
[ -z "$VERSION" ] && VERSION="0.0.0"
IPA="Iris-Palette-iOS-${VERSION}.ipa"
ADHOC=0
[ "${1:-}" = "--adhoc" ] && ADHOC=1

echo "==> 环境"
xcrun --sdk iphoneos --show-sdk-version >/dev/null || {
  echo "找不到 iphoneos SDK：请先安装 Xcode 或 Command Line Tools"; exit 1; }
SDKVER="$(xcrun --sdk iphoneos --show-sdk-version)"
echo "    iphoneos SDK ${SDKVER}"

echo "==> 清理"
rm -rf Build
mkdir -p "Build/Payload/${APP_NAME}.app"

echo "==> 编译（arm64 / iOS 16.0）"
# 递归收集 Sources（StylePort 摄影风格注入核心在子目录）；路径无空格。
SWIFT_FILES=$(find Sources -name '*.swift' -type f | sort)
xcrun -sdk iphoneos swiftc \
  -target arm64-apple-ios16.0 \
  -parse-as-library \
  -O -wmo \
  -framework UIKit -framework WebKit -framework Photos \
  -framework ImageIO -framework CoreGraphics -framework UniformTypeIdentifiers \
  -framework Vision -framework CoreImage -framework AVFoundation \
  -framework CoreVideo -framework VideoToolbox \
  -o "Build/Payload/${APP_NAME}.app/${APP_NAME}" \
  $SWIFT_FILES
echo "    $(du -h "Build/Payload/${APP_NAME}.app/${APP_NAME}" | cut -f1)"

echo "==> 装资源"
APP="Build/Payload/${APP_NAME}.app"
cp Resources/Info.plist                "$APP/Info.plist"
cp Resources/index.html                "$APP/index.html"
cp Resources/iris-ios-shim.js          "$APP/iris-ios-shim.js"
cp Resources/LaunchImage.png           "$APP/LaunchImage.png"
cp Resources/Icons/*.png               "$APP/"
# 端侧 AI 人像分割模型（MediaPipe Selfie Segmentation），随包内置、离线可用
if [ -d Resources/ml ]; then cp -R Resources/ml "$APP/ml"; fi
# 摄影风格注入所需的 donor 容器模板（StylePorter）
if [ -d Resources/Profiles ]; then cp -R Resources/Profiles "$APP/Profiles"; fi

echo "==> 校验 Info.plist"
plutil -lint "$APP/Info.plist"

if [ "$ADHOC" = "1" ]; then
  echo "==> ad-hoc 签名（真机仍需自签工具重签才能装）"
  codesign --force --sign - --timestamp=none "$APP"
  codesign -dv "$APP" 2>&1 | head -3 || true
fi

echo "==> 打包 ipa"
rm -f "$IPA"
(cd Build && zip -qry "../${IPA}" Payload)

echo "==> 结果"
echo "    ${IPA}  $(du -h "$IPA" | cut -f1)"
unzip -l "$IPA" | tail -6

echo
echo "未签名 ipa 不能直接装进普通 iPhone："
echo "  · 自签工具（Sideloadly / AltStore / 爱思助手）→ 用你自己的 Apple ID 重签后安装"
echo "  · 越狱 + TrollStore / AppSync → 可直接装"
echo "  · 想上架或 TestFlight → 需要 Apple Developer 账号做正式签名"
