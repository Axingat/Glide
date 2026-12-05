#!/bin/bash
#
# 构建 Wheel Inertia.app（arm64 / macOS 13+，ad-hoc 签名）
#
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Wheel Inertia"
APP="${APP_NAME}.app"
BIN="${APP}/Contents/MacOS/WheelInertia"

echo "==> 清理旧产物"
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"

echo "==> 校验 Info.plist"
plutil -lint Info.plist

echo "==> 编译 Swift"
xcrun swiftc \
  -O \
  -target arm64-apple-macos13.0 \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework IOKit \
  WheelInertia.swift \
  -o "${BIN}"
chmod +x "${BIN}"

echo "==> 拷贝 Info.plist"
cp Info.plist "${APP}/Contents/Info.plist"
plutil -lint "${APP}/Contents/Info.plist"

echo "==> ad-hoc 签名"
codesign --force --sign - "${APP}"
codesign -dv "${APP}" 2>&1

echo ""
echo "构建完成：$(pwd)/${APP}"
echo "运行：open \"${APP}\""
echo "自检：\"${APP}/Contents/MacOS/WheelInertia\" --self-test"
