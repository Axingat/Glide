import Foundation
import CoreGraphics

/// 合成完整的 Command 组合键：Command 按下 → 字母键 down/up → Command 抬起。
/// 只带 flag 的字母键在 Terminal 等应用里不稳定，必须补上真实的修饰键事件。
enum SyntheticKeyChord {
    static let commandKeyCode: CGKeyCode = 55

    static func events(for keyCode: CGKeyCode) -> [CGEvent] {
        guard let commandDown = modifierEvent(flags: .maskCommand),
              let keyDown = keyEvent(keyCode: keyCode,
                                     flags: .maskCommand,
                                     down: true),
              let keyUp = keyEvent(keyCode: keyCode,
                                   flags: .maskCommand,
                                   down: false),
              let commandUp = modifierEvent(flags: []) else {
            return []
        }
        return [commandDown, keyDown, keyUp, commandUp]
    }

    private static func modifierEvent(flags: CGEventFlags) -> CGEvent? {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(keyboardEventSource: source,
                                  virtualKey: commandKeyCode,
                                  keyDown: true) else { return nil }
        event.type = .flagsChanged
        event.flags = flags
        SyntheticScroll.markForSynthetic(event)
        return event
    }

    private static func keyEvent(keyCode: CGKeyCode,
                                 flags: CGEventFlags,
                                 down: Bool) -> CGEvent? {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(keyboardEventSource: source,
                                  virtualKey: keyCode,
                                  keyDown: down) else { return nil }
        event.flags = flags
        SyntheticScroll.markForSynthetic(event)
        return event
    }
}
