import Foundation
import CoreGraphics

/// 惯性滚动绑定的窗口。坐标均为 CG 全局坐标（左上原点，points）。
struct InertiaTarget: Equatable {
    let windowID: CGWindowID
    let pid: pid_t
    let frame: CGRect
    /// 松手时鼠标在窗口内的位置；定向投递时作为事件 location，保留窗口内滚动上下文。
    let anchor: CGPoint

    func contains(_ point: CGPoint) -> Bool {
        frame.contains(point)
    }
}

/// 惯性事件的投递决定。纯逻辑，自检可直接驱动。
enum InertiaRoute: Equatable {
    case bound(InertiaTarget)
    case cursor
    case drop
}

/// 惯性绑定策略：有绑定就只投递给绑定窗口，窗口消失则丢弃。
/// 决策与鼠标当前位置无关，鼠标移出原窗口后绝不会改投目标窗口。
struct InertiaTargetPolicy: Equatable {
    private(set) var target: InertiaTarget?

    mutating func bind(_ target: InertiaTarget?) {
        self.target = target
    }

    mutating func reset() {
        target = nil
    }

    func route(targetAlive: Bool) -> InertiaRoute {
        guard let target else { return .cursor }
        return targetAlive ? .bound(target) : .drop
    }

    /// 仅用于日志/测试：当前鼠标是否仍在原窗口内。
    func cursorInsideTarget(_ cursor: CGPoint) -> Bool {
        target?.contains(cursor) ?? false
    }
}
