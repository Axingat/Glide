#!/bin/bash
#
# 构建 Glide.app（arm64 / macOS 13+，ad-hoc 签名）
# 同时构建自检/CLI 测试二进制；CLI 不进入 .app 产物。
#
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Glide"
APP="${APP_NAME}.app"
BIN="${APP}/Contents/MacOS/Glide"
TEST_BIN=".build/GlideSelfTest"

echo "==> 清理旧产物"
rm -rf "${APP}" .build
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources" .build

echo "==> 校验 Info.plist"
plutil -lint Info.plist

echo "==> 准备 App 图标"
if [ ! -s Resources/AppIcon.icns ]; then
  ./scripts/make-icon.sh
fi

echo "==> 编译生产 App（Core/Input/Probe/Actions/UI/App，无 Tools）"
PROD_SOURCES=$(find Sources/Core Sources/Input Sources/Probe Sources/Actions Sources/UI Sources/App -name '*.swift' | sort)
xcrun swiftc \
  -O \
  -target arm64-apple-macos13.0 \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework QuartzCore \
  ${PROD_SOURCES} \
  -o "${BIN}"
chmod +x "${BIN}"

echo "==> 校验生产产物不含 CLI 符号"
for token in --self-test --probe --debug-buttons --pan-harness SelfTest ProbeCLI PanHarness DebugButtons; do
  if strings "${BIN}" | grep -Fq -- "${token}"; then
    echo "ERROR: 生产产物包含 CLI 符号: ${token}" >&2
    exit 1
  fi
done
echo "生产产物 CLI 符号：0"
if strings -a "${BIN}" | grep -Fq 'Wheel Int'; then
  echo "ERROR: 生产产物仍含旧产品名" >&2
  exit 1
fi
echo "生产产物旧产品名：0"

echo "==> 编译测试/CLI 二进制（全部 Sources，排除 App/main.swift）"
TEST_SOURCES=$(find Sources -name '*.swift' ! -path 'Sources/App/main.swift' | sort)
xcrun swiftc \
  -O \
  -target arm64-apple-macos13.0 \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework QuartzCore \
  ${TEST_SOURCES} \
  -o "${TEST_BIN}"
chmod +x "${TEST_BIN}"

echo "==> 拷贝 Info.plist 与 App 图标"
cp Info.plist "${APP}/Contents/Info.plist"
plutil -lint "${APP}/Contents/Info.plist"
cp Resources/AppIcon.icns "${APP}/Contents/Resources/AppIcon.icns"

echo "==> 校验仅 arm64"
ARCHS=$(lipo -archs "${BIN}")
if [ "${ARCHS}" != "arm64" ]; then
  echo "ERROR: 期望 arm64-only，实际架构: ${ARCHS}" >&2
  exit 1
fi

echo "==> ad-hoc 签名"
codesign --force --sign - "${APP}"
codesign -dv "${APP}" 2>&1

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Info.plist)
echo ""
echo "构建完成：$(pwd)/${APP}"
echo "版本：${VERSION} (build ${BUILD})"
echo "架构：${ARCHS}"
lipo -info "${BIN}"
echo "运行：open \"${APP}\""
echo "自检：\"${TEST_BIN}\" --self-test"
