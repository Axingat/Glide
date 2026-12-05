import Foundation
import CoreGraphics
enum CustomTriggerWindowText {
    static let prompt = "请按下任意鼠标键或键盘键…"
    static let subtitle = "按键实时显示在下方的捕获结果里"
    static let confirmTitle = "确定 (Enter)"
    static let cancelTitle = "取消 (Esc)"
}

/// 自定义触发键窗口的纯状态：捕获第一枚鼠标键或键盘键，确定后生效。
struct CustomTriggerCaptureModel: Equatable {
    private(set) var pending: TriggerBinding?

    var statusText: String {
        guard let pending else { return CustomTriggerWindowText.prompt }
        return "已捕获：\(pending.displayName)"
    }

    @discardableResult
    mutating func capture(_ binding: TriggerBinding) -> Bool {
        guard pending == nil else { return false }
        pending = binding
        return true
    }

    /// 从真实事件生成绑定；Esc 由窗口层提前处理，不会走到这里。
    @discardableResult
    mutating func capture(event: CGEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            guard PanButtonMigration.validRange.contains(button) else { return false }
            return capture(TriggerBinding(kind: .mouse,
                                           buttonNumber: button,
                                           keyCode: 0,
                                           modifiers: 0))
        case .keyDown:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            return capture(TriggerBinding(kind: .key,
                                           buttonNumber: 1,
                                           keyCode: code,
                                           modifiers: KeyNameCatalog.modifierBits(event.flags)))
        case .flagsChanged:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            guard let flag = KeyNameCatalog.modifierFlag(forKeyCode: code),
                  event.flags.contains(flag) else { return false }
            return capture(TriggerBinding(kind: .key,
                                           buttonNumber: 1,
                                           keyCode: code,
                                           modifiers: KeyNameCatalog.modifierBits(event.flags)))
        default:
            return false
        }
    }

    /// Enter 确定：取出当前结果并清空窗口状态；没有结果时返回 nil。
    mutating func takeConfirmed() -> TriggerBinding? {
        let binding = pending
        pending = nil
        return binding
    }

    /// Esc / 取消：只清空，不产生配置。
    mutating func reset() {
        pending = nil
    }
}
