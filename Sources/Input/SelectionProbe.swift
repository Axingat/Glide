import Foundation
import ApplicationServices

enum SelectionState: Equatable {
    case hasSelection
    case empty
    case unknown
}

/// 发 ⌘C 前预检焦点元素的 AXSelectedText；AX 不可用/报错一律按 unknown 放行。
/// 两次 AX 调用各 10ms 上限，最坏阻塞 tap 20ms；超时即按 unknown 继续复制。
enum SelectionProbe {
    static func classify(text: String?) -> SelectionState {
        guard let text else { return .empty }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .empty
            : .hasSelection
    }

    static func classify(result: AXError, value: CFTypeRef?) -> SelectionState {
        guard result == .success else { return .unknown }
        return classify(text: value as? String)
    }

    static func focusedSelection() -> SelectionState {
        guard AXIsProcessTrusted() else { return .unknown }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.01)
        var focusedValue: CFTypeRef?
        let focusedError = AXUIElementCopyAttributeValue(
            system,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue)
        guard focusedError == .success,
              let focusedValue,
              CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else {
            return .unknown
        }
        let focused = unsafeBitCast(focusedValue, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(focused, 0.01)
        var textValue: CFTypeRef?
        let textError = AXUIElementCopyAttributeValue(
            focused,
            kAXSelectedTextAttribute as CFString,
            &textValue)
        return classify(result: textError, value: textValue)
    }
}
