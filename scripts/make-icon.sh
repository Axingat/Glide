#!/bin/bash
#
# 用 SF Symbol magicmouse 渲染 Glide 的 AppIcon.icns。
# 幂等：重复运行覆盖 Resources/AppIcon.icns。不启动 App。
#
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="Resources/AppIcon.icns"
mkdir -p Resources

TMP=$(mktemp -d)
trap 'rm -rf "${TMP}"' EXIT
MASTER="${TMP}/icon_1024.png"
ICONSET="${TMP}/AppIcon.iconset"
mkdir -p "${ICONSET}"

cat > "${TMP}/render.swift" <<'SWIFT'
import AppKit

guard CommandLine.arguments.count >= 2 else {
    exit(2)
}
let masterPath = CommandLine.arguments[1]
let canvasSize: CGFloat = 1024
let background = NSColor(calibratedWhite: 0.96, alpha: 1)
let symbolColor = NSColor.darkGray

guard let base = NSImage(systemSymbolName: "magicmouse",
                         accessibilityDescription: "Glide")
    ?? NSImage(systemSymbolName: "computermouse",
               accessibilityDescription: "Glide") else {
    FileHandle.standardError.write(Data("magicmouse/computermouse SF Symbol unavailable\n".utf8))
    exit(1)
}

let palette = NSImage.SymbolConfiguration(paletteColors: [symbolColor])
let sized = NSImage.SymbolConfiguration(pointSize: 600, weight: .regular)
let symbol = base.withSymbolConfiguration(sized.applying(palette)) ?? base

let canvas = NSImage(size: NSSize(width: canvasSize, height: canvasSize),
                     flipped: false) { rect in
    background.setFill()
    NSBezierPath(roundedRect: rect,
                 xRadius: canvasSize * 0.22,
                 yRadius: canvasSize * 0.22).fill()

    let maxSide = canvasSize * 0.62
    let intrinsic = symbol.size
    let scale = min(maxSide / max(intrinsic.width, 1),
                    maxSide / max(intrinsic.height, 1))
    let drawSize = NSSize(width: intrinsic.width * scale,
                          height: intrinsic.height * scale)
    let drawRect = NSRect(x: (canvasSize - drawSize.width) / 2,
                          y: (canvasSize - drawSize.height) / 2,
                          width: drawSize.width,
                          height: drawSize.height)
    symbol.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
    return true
}

guard let tiff = canvas.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    exit(1)
}
try png.write(to: URL(fileURLWithPath: masterPath))
SWIFT

xcrun swift "${TMP}/render.swift" "${MASTER}"

for spec in \
    "16 icon_16x16.png" \
    "32 icon_16x16@2x.png" \
    "32 icon_32x32.png" \
    "64 icon_32x32@2x.png" \
    "128 icon_128x128.png" \
    "256 icon_128x128@2x.png" \
    "256 icon_256x256.png" \
    "512 icon_256x256@2x.png" \
    "512 icon_512x512.png" \
    "1024 icon_512x512@2x.png"; do
    set -- ${spec}
    sips -z "$1" "$1" "${MASTER}" --out "${ICONSET}/$2" >/dev/null
done

TMP_ICNS="${TMP}/AppIcon.icns"
iconutil -c icns "${ICONSET}" -o "${TMP_ICNS}"
mv "${TMP_ICNS}" "${OUT}"

BYTES=$(stat -f%z "${OUT}")
echo "AppIcon.icns：${OUT} (${BYTES} bytes)"
