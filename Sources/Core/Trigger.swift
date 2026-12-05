import Foundation
/// 平移按键配置的迁移与范围校验。
enum PanButtonMigration {
    static let defaultButton: Int64 = 1       // 新映射：1 = 右键
    static let validRange: ClosedRange<Int64> = 0...31

    /// 旧 panButtonNumber 的 0左/1右/2中/3后退/4前进 与新映射一致，直接沿用。
    static func resolved(storedTrigger: Int64?, legacy: Int64?) -> Int64 {
        clamp(storedTrigger ?? legacy ?? defaultButton)
    }

    static func clamp(_ button: Int64) -> Int64 {
        min(max(button, validRange.lowerBound), validRange.upperBound)
    }
}

enum TriggerKind: String, Codable {
    case mouse
    case key
}

struct TriggerBinding: Equatable {
    var kind: TriggerKind
    var buttonNumber: Int64
    var keyCode: Int64
    var modifiers: UInt64

    static let defaultBinding = TriggerBinding(kind: .mouse,
                                                buttonNumber: 1,
                                                keyCode: 0,
                                                modifiers: 0)
}
