import Foundation
struct Settings: Codable, Equatable {
    var enabled = true
    var panSensitivity = ScrollSpeed.defaultValue
    var triggerKind: TriggerKind = .mouse
    var triggerButtonNumber: Int64 = 1
    var triggerKeyCode: Int64 = 0
    var triggerModifiers: UInt64 = 0
    var copyPasteEnabled = true

    static let obsoleteKeys = [
        "speedMultiplier", "decay", "stopThreshold",
        "backButtonNumber", "panReverse", "maxVelocity",
    ]

    static let migratedKeys = [
        "enabled", "panSensitivity", "panButtonNumber",
        "triggerButtonNumber", "triggerKind", "triggerKeyCode",
        "triggerModifiers", "copyPasteEnabled", "settingsVersion",
    ] + obsoleteKeys

    func sanitized() -> Settings {
        var s = self
        s.panSensitivity = ScrollSpeed.snapped(s.panSensitivity)
        s.triggerButtonNumber = PanButtonMigration.clamp(s.triggerButtonNumber)
        if s.triggerKind == .key && s.triggerKeyCode < 0 {
            s.triggerKind = .mouse
        }
        return s
    }

    /// 唯一迁移表：旧标量键 → Settings；未知键不读取、不删除。
    static func migrate(from defaults: UserDefaults) -> Settings {
        var s = Settings()
        if defaults.object(forKey: "enabled") != nil {
            s.enabled = defaults.bool(forKey: "enabled")
        }
        if let speed = (defaults.object(forKey: "panSensitivity") as? NSNumber)?.doubleValue {
            s.panSensitivity = speed
        }
        let storedTrigger = (defaults.object(forKey: "triggerButtonNumber") as? NSNumber)?.int64Value
        let legacyButton = (defaults.object(forKey: "panButtonNumber") as? NSNumber)?.int64Value
        s.triggerButtonNumber = PanButtonMigration.resolved(storedTrigger: storedTrigger,
                                                             legacy: legacyButton)
        if let raw = defaults.string(forKey: "triggerKind"),
           let kind = TriggerKind(rawValue: raw) {
            s.triggerKind = kind
        }
        s.triggerKeyCode = (defaults.object(forKey: "triggerKeyCode") as? NSNumber)?.int64Value ?? 0
        s.triggerModifiers = (defaults.object(forKey: "triggerModifiers") as? NSNumber)?.uint64Value ?? 0
        if s.triggerKind == .key, defaults.object(forKey: "triggerKeyCode") == nil {
            s.triggerKind = .mouse
        }
        if defaults.object(forKey: "copyPasteEnabled") != nil {
            s.copyPasteEnabled = defaults.bool(forKey: "copyPasteEnabled")
        }
        return s.sanitized()
    }
}

final class SettingsStore {
    static let storageKey = "settings.v1"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> Settings {
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode(Settings.self, from: data) {
            return decoded.sanitized()
        }
        let migrated = Settings.migrate(from: defaults)
        save(migrated)
        for key in Settings.migratedKeys {
            defaults.removeObject(forKey: key)
        }
        return migrated
    }

    func save(_ settings: Settings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

/// UIScrollView 语义的惯性参数。
/// 速度单位 pt/ms；decelerationRate 是每毫秒速度保留比例。
