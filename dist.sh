#!/bin/bash
#
# 构建 Glide 1.0 分发产物：zip / dmg / sha256，并回填 Homebrew cask。
# 不启动 App。
#
set -euo pipefail
cd "$(dirname "$0")"

APP="Glide.app"
DIST="dist"
CASK="homebrew-glide/Casks/glide.rb"

./build.sh

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
ZIP_NAME="Glide-${VERSION}.zip"
DMG_NAME="Glide-${VERSION}.dmg"
ZIP_PATH="${DIST}/${ZIP_NAME}"
DMG_PATH="${DIST}/${DMG_NAME}"

rm -rf "${DIST}"
mkdir -p "${DIST}"

echo "==> 打包 zip"
ditto -c -k --sequesterRsrc --keepParent "${APP}" "${ZIP_PATH}"

echo "==> 打包 dmg"
TMP_IMAGE=$(mktemp -d)
trap 'rm -rf "${TMP_IMAGE}"' EXIT
cp -R "${APP}" "${TMP_IMAGE}/"
hdiutil create \
  -volname "Glide" \
  -srcfolder "${TMP_IMAGE}" \
  -ov -format UDZO \
  "${DMG_PATH}"

echo "==> 生成 sha256"
(
  cd "${DIST}"
  shasum -a 256 "${ZIP_NAME}" "${DMG_NAME}" > sha256.txt
)

ZIP_SHA=$(awk -v name="${ZIP_NAME}" '$2 == name { print $1 }' "${DIST}/sha256.txt")
if [ -z "${ZIP_SHA}" ]; then
  echo "ERROR: 未取得 ${ZIP_NAME} 的 sha256" >&2
  exit 1
fi

echo "==> 回填 cask"
/usr/bin/ruby -e '
path, version, sha = ARGV
text = File.read(path)
text.sub!(/^  version ".*"$/) { "  version \"#{version}\"" }
text.sub!(/^  url ".*"$/) { "  url \"https://example.com/Glide-#{version}.zip\" # 发布时替换为真实 URL" }
text.sub!(/^  sha256 ".*"$/) { "  sha256 \"#{sha}\"" }
File.write(path, text)
' "${CASK}" "${VERSION}" "${ZIP_SHA}"

echo "==> 校验 cask 语法"
ruby -c "${CASK}"

echo ""
echo "分发产物："
echo "  ${ZIP_PATH}"
echo "  ${DMG_PATH}"
echo "  ${DIST}/sha256.txt"
echo ""
cat "${DIST}/sha256.txt"
echo ""
echo "已回填 cask：${CASK}"
