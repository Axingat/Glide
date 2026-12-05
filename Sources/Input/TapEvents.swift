import Foundation
import CoreGraphics
/// 事件 tap 的 mask。滚轮完全不在 mask 内：不做任何滚轮处理。
enum TapEvents {
    private static func bit(_ type: CGEventType) -> CGEventMask {
        CGEventMask(1) << type.rawValue
    }

    static let mask: CGEventMask =
        bit(.leftMouseDown) | bit(.leftMouseUp) | bit(.leftMouseDragged) |
        bit(.rightMouseDown) | bit(.rightMouseUp) | bit(.rightMouseDragged) |
        bit(.otherMouseDown) | bit(.otherMouseUp) | bit(.otherMouseDragged) |
        bit(.mouseMoved) | bit(.keyDown) | bit(.keyUp) | bit(.flagsChanged)

    static let includesScrollWheel: Bool = (mask & bit(.scrollWheel)) != 0
}
