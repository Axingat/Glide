import Foundation
import CoreGraphics
enum CopyPasteConfig {
    static let longPressMs: Double = 450
    static let moveTolerance: Double = 4
    static let copyKey: CGKeyCode = 8
    static let pasteKey: CGKeyCode = 9
    static let longPressDuration: TimeInterval = longPressMs / 1000.0
}

/// 长按左键复制判定：只有按住够久且几乎不移动才触发。
struct LeftLongPressState {
    private(set) var startedAt: TimeInterval?
    private(set) var startPoint: CGPoint = .zero
    private(set) var copied = false

    var isPending: Bool { startedAt != nil }
    var isCopied: Bool { copied }

    mutating func begin(point: CGPoint, timestamp: TimeInterval) {
        startedAt = timestamp
        startPoint = point
        copied = false
    }

    /// 返回 true 表示仍待判定；位置或 raw delta 达到阈值即取消。
    @discardableResult
    mutating func moved(to point: CGPoint, rawDelta: CGSize) -> Bool {
        guard let _ = startedAt else { return false }
        let dx = point.x - startPoint.x
        let dy = point.y - startPoint.y
        let positionMove = hypot(dx, dy)
        let rawMove = hypot(rawDelta.width, rawDelta.height)
        if max(positionMove, rawMove) >= CopyPasteConfig.moveTolerance {
            startedAt = nil
            return false
        }
        return true
    }

    @discardableResult
    mutating func tick(now: TimeInterval) -> Bool {
        guard let start = startedAt,
              now - start >= CopyPasteConfig.longPressDuration else { return false }
        startedAt = nil
        copied = true
        return true
    }

    /// 松手返回 true 表示本次按下已复制，调用方需吞 up 并补一次单击取消选区。
    mutating func release() -> Bool {
        let didCopy = copied
        startedAt = nil
        copied = false
        return didCopy
    }

    mutating func reset() {
        startedAt = nil
        copied = false
    }
}
