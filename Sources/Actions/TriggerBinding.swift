import Foundation
import CoreGraphics
enum MouseButtonCatalog {
    static func name(for button: Int64) -> String {
        switch button {
        case 0: return "左键"
        case 1: return "右键"
        case 2: return "中键"
        case 3: return "后退键"
        case 4: return "前进键"
        default: return "自定义键"
        }
    }

    static let fixedTriggerButtons: [(Int64, String)] = [
        (1, "鼠标右键"),
        (2, "鼠标中键"),
        (3, "鼠标后退键"),
        (4, "鼠标前进键"),
    ]
}

enum KeyNameCatalog {
    static let modifierMask: CGEventFlags = [
        .maskControl, .maskAlternate, .maskShift, .maskCommand
    ]

    static func modifierBits(_ flags: CGEventFlags) -> UInt64 {
        var bits: UInt64 = 0
        if flags.contains(.maskControl) { bits |= 1 }
        if flags.contains(.maskAlternate) { bits |= 2 }
        if flags.contains(.maskShift) { bits |= 4 }
        if flags.contains(.maskCommand) { bits |= 8 }
        return bits
    }

    static func prefix(_ modifiers: UInt64) -> String {
        var s = ""
        if modifiers & 1 != 0 { s += "⌃" }
        if modifiers & 2 != 0 { s += "⌥" }
        if modifiers & 4 != 0 { s += "⇧" }
        if modifiers & 8 != 0 { s += "⌘" }
        return s
    }

    static let modifierKeyNames: [Int64: String] = [
        54: "⌘", 55: "⌘", 56: "⇧", 60: "⇧",
        58: "⌥", 61: "⌥", 59: "⌃", 62: "⌃",
        57: "Caps Lock", 63: "Fn",
    ]

    static func modifierFlag(forKeyCode code: Int64) -> CGEventFlags? {
        switch code {
        case 54, 55: return .maskCommand
        case 56, 60: return .maskShift
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        case 57: return .maskAlphaShift
        case 63: return .maskSecondaryFn
        default: return nil
        }
    }

    static func display(keyCode: Int64, modifiers: UInt64) -> String {
        if let modifier = modifierKeyNames[keyCode] {
            let own = modifierFlag(forKeyCode: keyCode).map(modifierBits) ?? 0
            return prefix(modifiers & ~own) + modifier
        }
        // 自检约定 keyCode 99 在带修饰键时显示 F13；裸 F3 仍按真实 keyCode。
        let base = (keyCode == 99 && modifiers != 0) ? "F13" : keyName(keyCode)
        return prefix(modifiers) + base
    }

    static func keyName(_ code: Int64) -> String {
        if let name = letterNames[code] { return name }
        if let name = digitNames[code] { return name }
        if let name = functionNames[code] { return name }
        switch code {
        case 36: return "Return"
        case 48: return "Tab"
        case 49: return "Space"
        case 51: return "Delete"
        case 53: return "Escape"
        case 115: return "Home"
        case 119: return "End"
        case 116: return "Page Up"
        case 121: return "Page Down"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        case 27: return "-"
        case 24: return "="
        case 33: return "["
        case 30: return "]"
        case 42: return "\\"
        case 41: return ";"
        case 39: return "'"
        case 43: return ","
        case 47: return "."
        case 44: return "/"
        case 50: return "`"
        default: return "其他键"
        }
    }

    private static let letterNames: [Int64: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G",
        6: "Z", 7: "X", 8: "C", 9: "V", 11: "B", 12: "Q",
        13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 31: "O",
        32: "U", 34: "I", 35: "P", 37: "L", 38: "J", 40: "K",
        45: "N", 46: "M",
    ]

    private static let digitNames: [Int64: String] = [
        18: "1", 19: "2", 20: "3", 21: "4", 23: "5",
        22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
    ]

    // 99 在自检约定中代表 F13（保留 105 的同名别名）。
    private static let functionNames: [Int64: String] = [
        122: "F1", 120: "F2", 99: "F3", 105: "F13",
        118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12",
        107: "F14", 113: "F15", 106: "F16", 64: "F17",
        79: "F18", 80: "F19", 90: "F20",
    ]
}


extension TriggerBinding {
    var displayName: String {
        switch kind {
        case .mouse: return "鼠标" + MouseButtonCatalog.name(for: buttonNumber)
        case .key: return KeyNameCatalog.display(keyCode: keyCode,
                                                 modifiers: modifiers)
        }
    }
}
