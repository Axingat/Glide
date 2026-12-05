import Foundation
import CoreGraphics
/// 事件 tap 的 mask。滚轮仅在右键缩放门控时处理，其余原样放行。
enum TapEvents {
    private static func bit(_ type: CGEventType) -> CGEventMask {
        CGEventMask(1) << type.rawValue
    }

    static let mask: CGEventMask =
        bit(.leftMouseDown) | bit(.leftMouseUp) | bit(.leftMouseDragged) |
        bit(.rightMouseDown) | bit(.rightMouseUp) | bit(.rightMouseDragged) |
        bit(.otherMouseDown) | bit(.otherMouseUp) | bit(.otherMouseDragged) |
        bit(.mouseMoved) | bit(.keyDown) | bit(.keyUp) | bit(.flagsChanged) |
        bit(.scrollWheel)

    static let includesScrollWheel: Bool = (mask & bit(.scrollWheel)) != 0
}
