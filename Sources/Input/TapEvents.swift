import Foundation
import CoreGraphics

/// 事件 tap 的 mask。滚轮仅在右键缩放门控时处理，其余原样放行。
enum TapEvents {
    private static func bit(_ type: CGEventType) -> CGEventMask {
        CGEventMask(1) << type.rawValue
    }

    private static let baseMask: CGEventMask =
        bit(.leftMouseDown) | bit(.leftMouseUp) | bit(.leftMouseDragged) |
        bit(.rightMouseDown) | bit(.rightMouseUp) | bit(.rightMouseDragged) |
        bit(.otherMouseDown) | bit(.otherMouseUp) | bit(.otherMouseDragged) |
        bit(.keyDown) | bit(.keyUp) | bit(.flagsChanged) |
        bit(.scrollWheel)

    /// 鼠标触发时移动只在拖动事件里到达；键盘触发时才需要裸 mouseMoved。
    static func mask(for kind: TriggerKind) -> CGEventMask {
        kind == .key ? baseMask | bit(.mouseMoved) : baseMask
    }

    static let includesScrollWheel: Bool = (baseMask & bit(.scrollWheel)) != 0
}
