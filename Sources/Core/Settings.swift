import Foundation

enum ZoomMode: String, Codable, CaseIterable {
    case pinch
    case commandScroll
}

enum ZoomStepConfig {
    static let choices: [Double] = [0.03, 0.05, 0.10]
    static let defaultValue = 0.05

    static func title(_ value: Double) -> String {
        switch value {
        case 0.03: return "细 3%"
        case 0.05: return "标准 5%"
        case 0.10: return "快 10%"
        default: return String(format: "%.0f%%", value * 100)
        }
    }

    static func snapped(_ value: Double) -> Double {
        guard value.isFinite else { return defaultValue }
        var best = choices[0]
        for choice in choices.dropFirst() {
            if abs(choice - value) < abs(best - value) { best = choice }
        }
        return best
    }
}

struct Settings: Codable, Equatable {
    var enabled = true
    var panSensitivity = ScrollSpeed.defaultValue
    var triggerKind: TriggerKind = .mouse
    var triggerButtonNumber: Int64 = 1
    var triggerKeyCode: Int64 = 0
    var triggerModifiers: UInt64 = 0
    var copyPasteEnabled = true
    var zoomMode: ZoomMode = .pinch
    var zoomStep = ZoomStepConfig.defaultValue

    private enum CodingKeys: String, CodingKey {
        case enabled, panSensitivity, triggerKind, triggerButtonNumber,
             triggerKeyCode, triggerModifiers, copyPasteEnabled, zoomMode, zoomStep
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        panSensitivity = try c.decodeIfPresent(Double.self, forKey: .panSensitivity)
            ?? ScrollSpeed.defaultValue
        triggerKind = try c.decodeIfPresent(TriggerKind.self, forKey: .triggerKind) ?? .mouse
        triggerButtonNumber = try c.decodeIfPresent(Int64.self, forKey: .triggerButtonNumber) ?? 1
        triggerKeyCode = try c.decodeIfPresent(Int64.self, forKey: .triggerKeyCode) ?? 0
        triggerModifiers = try c.decodeIfPresent(UInt64.self, forKey: .triggerModifiers) ?? 0
        copyPasteEnabled = try c.decodeIfPresent(Bool.self, forKey: .copyPasteEnabled) ?? true
        zoomMode = try c.decodeIfPresent(ZoomMode.self, forKey: .zoomMode) ?? .pinch
        zoomStep = ZoomStepConfig.snapped(
            try c.decodeIfPresent(Double.self, forKey: .zoomStep)
                ?? ZoomStepConfig.defaultValue)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(panSensitivity, forKey: .panSensitivity)
        try c.encode(triggerKind, forKey: .triggerKind)
        try c.encode(triggerButtonNumber, forKey: .triggerButtonNumber)
        try c.encode(triggerKeyCode, forKey: .triggerKeyCode)
        try c.encode(triggerModifiers, forKey: .triggerModifiers)
        try c.encode(copyPasteEnabled, forKey: .copyPasteEnabled)
        try c.encode(zoomMode, forKey: .zoomMode)
        try c.encode(zoomStep, forKey: .zoomStep)
    }

    static let obsoleteKeys = [
        "speedMultiplier", "decay", "stopThreshold",
        "backButtonNumber", "panReverse", "maxVelocity",
        "collapseSelection",
    ]

    static let migratedKeys = [
        "enabled", "panSensitivity", "panButtonNumber",
        "triggerButtonNumber", "triggerKind", "triggerKeyCode",
        "triggerModifiers", "copyPasteEnabled", "zoomStep", "settingsVersion",
    ] + obsoleteKeys

    func sanitized() -> Settings {
        var s = self
        s.panSensitivity = ScrollSpeed.snapped(s.panSensitivity)
        s.triggerButtonNumber = PanButtonMigration.clamp(s.triggerButtonNumber)
        s.zoomStep = ZoomStepConfig.snapped(s.zoomStep)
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
    static let newDomain = "local.glide"
    static let legacyDomain = "local.wheel-inertia"
    static let migrationMarkerKey = "migratedFromWheelInertia"

    let defaults: UserDefaults
    private let migrationSource: UserDefaults?

    /// 生产入口：新域 local.glide，旧域只读迁移。
    convenience init() {
        let new = UserDefaults(suiteName: Self.newDomain) ?? .standard
        let old = UserDefaults(suiteName: Self.legacyDomain)
        self.init(defaults: new, migrationSource: old)
    }

    init(defaults: UserDefaults, migrationSource: UserDefaults? = nil) {
        self.defaults = defaults
        self.migrationSource = migrationSource
    }

    func load() -> Settings {
        migrateLegacyDomainIfNeeded()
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

    /// 仅首次：新域无配置且旧域有配置时搬一次；旧域只读，不删除。
    private func migrateLegacyDomainIfNeeded() {
        guard let old = migrationSource else { return }
        if defaults.bool(forKey: Self.migrationMarkerKey) { return }
        if hasConfiguration(defaults) { return }
        guard hasConfiguration(old) else { return }

        if let data = old.data(forKey: Self.storageKey) {
            defaults.set(data, forKey: Self.storageKey)
        } else {
            for key in Settings.migratedKeys {
                if let value = old.object(forKey: key) {
                    defaults.set(value, forKey: key)
                }
            }
        }
        defaults.set(true, forKey: Self.migrationMarkerKey)
    }

    private func hasConfiguration(_ defaults: UserDefaults) -> Bool {
        if defaults.object(forKey: Self.storageKey) != nil { return true }
        if defaults.bool(forKey: Self.migrationMarkerKey) { return true }
        return Settings.migratedKeys.contains { defaults.object(forKey: $0) != nil }
    }
}

/// UIScrollView 语义的惯性参数。
/// 速度单位 pt/ms；decelerationRate 是每毫秒速度保留比例。
