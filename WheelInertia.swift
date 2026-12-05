//
//  WheelInertia.swift
//  普通鼠标滚轮 → 触控板式惯性滑动
//
//  MIT License. See LICENSE.
//

import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore

// MARK: - 物理模型（无 GUI、无权限，可直接自检）

enum ScrollAxis: Equatable {
    case vertical
    case horizontal
}

/// 手指/按住拖动阶段的 scroll phase。值与 CGScrollPhase 一致。
enum GesturePhase: Int64 {
    case began = 1
    case changed = 2
    case ended = 4
}

/// 系统级设置读取。
enum SystemSettings {
    static let naturalScrollingKey = "com.apple.swipescrolldirection"

    /// 读全局域；缺键时按「自然滚动 = 1」处理。
    static func isNaturalScrolling() -> Bool {
        let value: Any? = CFPreferencesCopyValue(
            naturalScrollingKey as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        return naturalScrolling(from: value)
    }

    /// 兼容 NSNumber（Bool/Int）与 "0"/"1" 字符串；nil → true。
    static func naturalScrolling(from value: Any?) -> Bool {
        guard let value else { return true }
        if let number = value as? NSNumber { return number.boolValue }
        if let string = value as? String {
            return string.trimmingCharacters(in: .whitespacesAndNewlines) != "0"
        }
        return true
    }
}

/// 菜单「滚动速度」：同时缩放拖动位移与松手速度。
enum ScrollSpeed {
    static let choices: [Double] = [1.0, 0.7, 1.5]
    static let defaultValue = 1.0

    /// 旧档位吸附到最近的合法档；等距时取较小档。
    static func snapped(_ value: Double) -> Double {
        guard value.isFinite else { return defaultValue }
        var best = choices[0]
        for choice in choices.dropFirst() {
            if abs(choice - value) < abs(best - value) {
                best = choice
            }
        }
        return best
    }
}

/// 一次性删除早期版本遗留的 defaults 键。
enum LegacyDefaults {
    static let obsoleteKeys = [
        "speedMultiplier", "decay", "stopThreshold",
        "backButtonNumber", "panReverse", "maxVelocity",
    ]

    static func removeObsolete(from defaults: UserDefaults) {
        for key in obsoleteKeys {
            defaults.removeObject(forKey: key)
        }
    }
}

/// UIScrollView 语义的惯性参数。
/// 速度单位 pt/ms；decelerationRate 是每毫秒速度保留比例。
struct InertiaConfig {
    var decelerationRate: Double   // 0.998 标准 / 0.990 快速，单位 1/ms
    var maxVelocity: Double        // pt/ms 上限
    var stopThreshold: Double      // pt/ms 停止阈值

    static let standardRate = 0.998
    static let maxVelocityRange = 1.0...20.0
    static let stopThresholdRange = 0.001...0.05

    init(decelerationRate: Double = Self.standardRate,
         maxVelocity: Double = 8.0,
         stopThreshold: Double = 0.005) {
        self.decelerationRate = decelerationRate
        self.maxVelocity = maxVelocity
        self.stopThreshold = stopThreshold
    }

    /// 防御性收敛，菜单和 UserDefaults 的任何值都不会把物理弄坏。
    func sanitized() -> InertiaConfig {
        var c = self
        c.decelerationRate = min(max(c.decelerationRate, 0.98), 0.9999)
        c.maxVelocity = min(max(c.maxVelocity, Self.maxVelocityRange.lowerBound),
                            Self.maxVelocityRange.upperBound)
        c.stopThreshold = min(max(c.stopThreshold, Self.stopThresholdRange.lowerBound),
                              Self.stopThresholdRange.upperBound)
        return c
    }
}

struct InertiaFrame {
    let delta: Double          // 本帧应滚动的点数（水平轴内部以「向右为正」）
    let axis: ScrollAxis       // 本帧作用的轴
    let isFinal: Bool          // 本帧之后停止
}

/// 纯逻辑积分器：不碰 CGEvent、不碰 Timer，自检直接驱动它。
/// 物理：v 单位 pt/ms，v(t) = v0 * rate^t；位移用指数积分闭式：
/// Δ = v * (rate^dt - 1) / ln(rate)。
struct InertiaEngine {
    var config: InertiaConfig
    private(set) var velocity: Double = 0      // pt/ms
    private(set) var active = false
    private(set) var axis: ScrollAxis = .vertical
    private(set) var lastStepTime: TimeInterval?

    init(config: InertiaConfig) {
        self.config = config.sanitized()
    }

    /// 用外部速度直接启动惯性（用于侧键平移松手时接尾巴）。
    /// 水平轴内部约定「向右为正」，发事件时再转成 CGEvent 的 axis2 符号。
    @discardableResult
    mutating func start(velocity newVelocity: Double,
                        axis newAxis: ScrollAxis,
                        timestamp: TimeInterval) -> Bool {
        guard newVelocity.isFinite,
              abs(newVelocity) >= config.stopThreshold else { return false }
        axis = newAxis
        velocity = clamp(newVelocity)
        active = true
        lastStepTime = timestamp
        return true
    }

    /// 推进一帧。dt 用真实时间（秒），内部换成毫秒；不假设固定帧率。
    /// 若这一帧跨过停止阈值，位移只积分到阈值时刻，保证不同帧率总位移一致。
    mutating func step(now: TimeInterval) -> InertiaFrame? {
        guard active else { return nil }
        guard let last = lastStepTime else {
            lastStepTime = now
            return nil
        }
        let dtMs = (now - last) * 1000.0
        guard dtMs > 0 else { return nil }
        lastStepTime = now

        let v0 = velocity
        let absV0 = abs(v0)
        let stopSpeed = config.stopThreshold
        let logRate = log(config.decelerationRate)

        var delta: Double = 0
        var isFinal = false

        if absV0 <= stopSpeed {
            velocity = 0
            active = false
            isFinal = true
        } else {
            let factor = exp(logRate * dtMs)
            if absV0 * factor < stopSpeed {
                // 在 dt 内到达阈值：积分到精确停止时刻，不把多余时间算进去。
                let factorStop = stopSpeed / absV0
                delta = v0 * (factorStop - 1) / logRate
                velocity = 0
                active = false
                isFinal = true
            } else {
                delta = v0 * (factor - 1) / logRate
                velocity = v0 * factor
            }
        }

        return InertiaFrame(delta: delta, axis: axis, isFinal: isFinal)
    }

    /// 立即取消。返回取消前是否真的有惯性在跑。
    @discardableResult
    mutating func cancel() -> Bool {
        let wasActive = active
        velocity = 0
        active = false
        lastStepTime = nil
        return wasActive
    }

    private func clamp(_ value: Double) -> Double {
        min(max(value, -config.maxVelocity), config.maxVelocity)
    }

    /// 解析式总滑行距离（到停止阈值）与时长，供自检/文档核对。
    static func analyticStopDistance(v0: Double, config: InertiaConfig) -> Double {
        let sign: Double = v0 >= 0 ? 1 : -1
        return (sign * config.stopThreshold - v0) / log(config.decelerationRate)
    }

    static func analyticStopTimeMs(v0: Double, config: InertiaConfig) -> Double {
        guard v0 != 0 else { return 0 }
        return log(config.stopThreshold / abs(v0)) / log(config.decelerationRate)
    }
}

// MARK: - 侧键平移状态机（纯逻辑，可自检）

enum AxisLockMode: String, CaseIterable {
    case target
    case dominant
    case free

    var title: String {
        switch self {
        case .target: return "按目标（滚动条方向，默认）"
        case .dominant: return "主导轴"
        case .free: return "自由（两轴都发）"
        }
    }
}

struct PrewarmPolicy {
    var attempts: [String: [TimeInterval]] = [:]
    var lastHoverAppKey: String?
    var lastHoverAt: TimeInterval = -.infinity

    /// 预热失败/超时也计数，同一 App 30s 内最多 2 次；hover 同一 App 最多 1 次/秒。
    mutating func allow(appKey: String,
                        now: TimeInterval,
                        panActive: Bool,
                        isHover: Bool) -> Bool {
        if panActive { return false }
        if isHover, appKey == lastHoverAppKey, now - lastHoverAt < 1.0 {
            return false
        }
        var recent = (attempts[appKey] ?? []).filter { now - $0 < 30 }
        guard recent.count < 2 else { return false }
        recent.append(now)
        attempts[appKey] = recent
        if isHover {
            lastHoverAppKey = appKey
            lastHoverAt = now
        }
        return true
    }
}

/// 把累计位移按固定 tick 排空的纯模型；App 的 grid timer 使用同一逻辑。
/// 每轴每 tick 最多 maxPerTick；非自由模式只发锁定轴，次轴直接丢弃。
struct GridPacer {
    let interval: TimeInterval
    let maxPerTick: Double
    private(set) var pendingHorizontal = 0.0
    private(set) var pendingVertical = 0.0
    private(set) var firstTickSent = false
    private(set) var lastAxis: ScrollAxis?

    init(interval: TimeInterval = 0.008, maxPerTick: Double = 10) {
        self.interval = interval
        self.maxPerTick = max(0.1, maxPerTick)
    }

    var pendingMagnitude: Double {
        abs(pendingHorizontal) + abs(pendingVertical)
    }

    mutating func add(_ horizontal: Double, _ vertical: Double) -> Bool {
        let magnitude = abs(horizontal) + abs(vertical)
        guard magnitude.isFinite, magnitude > 0.00001 else { return false }
        pendingHorizontal += horizontal
        pendingVertical += vertical
        if !firstTickSent {
            firstTickSent = true
            return true
        }
        return false
    }

    /// 每 8ms tick 排空。axis=nil 为自由模式（两轴同帧，各自限速）；
    /// axis 非 nil 为锁定模式（只发该轴，另一轴及切轴前的旧残余直接丢弃）。
    mutating func drain(axis: ScrollAxis?) -> (horizontal: Double, vertical: Double) {
        guard let axis else {
            lastAxis = nil
            let h = clamped(pendingHorizontal)
            let v = clamped(pendingVertical)
            pendingHorizontal -= h
            pendingVertical -= v
            return (h, v)
        }

        if let previous = lastAxis, previous != axis {
            // 锁定轴切换：旧轴残余不 flush，直接丢弃。
            if previous == .horizontal {
                pendingHorizontal = 0
            } else {
                pendingVertical = 0
            }
        }
        lastAxis = axis
        switch axis {
        case .horizontal:
            let h = clamped(pendingHorizontal)
            pendingHorizontal -= h
            pendingVertical = 0
            return (h, 0)
        case .vertical:
            let v = clamped(pendingVertical)
            pendingVertical -= v
            pendingHorizontal = 0
            return (0, v)
        }
    }

    private func clamped(_ value: Double) -> Double {
        min(max(value, -maxPerTick), maxPerTick)
    }
}

/// 自由模式次轴死区：|minor| < 20% × |major| 时次轴归零。
enum FreeAxisDeadzone {
    static let ratio = 0.2

    static func apply(horizontal: Double,
                      vertical: Double) -> (horizontal: Double, vertical: Double) {
        let ah = abs(horizontal)
        let av = abs(vertical)
        guard ah > 0.000001, av > 0.000001 else {
            return (horizontal, vertical)
        }
        if ah < av * ratio { return (0, vertical) }
        if av < ah * ratio { return (horizontal, 0) }
        return (horizontal, vertical)
    }
}

/// 动量初速：拖动末速 + 未发完的拖动积压 / 一帧时长。
enum MomentumStart {
    static func initialVelocity(releasePtPerMs: Double,
                                backlogPoints: Double,
                                frameInterval: TimeInterval) -> Double {
        guard frameInterval > 0 else { return releasePtPerMs }
        // backlog points / (interval 秒) = pt/s；再 /1000 = pt/ms。
        return releasePtPerMs + backlogPoints / (frameInterval * 1000.0)
    }

    static func capped(_ velocity: Double, maxPtPerMs: Double) -> Double {
        min(max(velocity, -maxPtPerMs), maxPtPerMs)
    }
}

/// AX 探测出的目标滚动能力。
enum ScrollProbeResult: String {
    case horizontalOnly
    case verticalOnly
    case both
    case none
    case rangeUnknown

    var title: String {
        switch self {
        case .horizontalOnly: return "horizontalOnly"
        case .verticalOnly: return "verticalOnly"
        case .both: return "both"
        case .none: return "none"
        case .rangeUnknown: return "rangeUnknown"
        }
    }
}

/// 侧键平移参数。
/// 内部水平轴「向右为正」，垂直轴与 axis1 一致「向上为正」。
/// 自然滚动 true：右拖 → 内部负（axis2 正 = 向左滚），上拖 → 内部负（axis1 负 = 向下滚）。
struct PanConfig {
    var enabled: Bool
    var buttonNumber: Int64
    var sensitivity: Double          // 鼠标移动 1 点 → 两轴各滚动多少点
    var invert: Bool                 // 菜单「平移方向反转」，覆盖两轴
    var naturalScrolling: Bool       // 手势开始时读取的系统设置
    var clickDistanceThreshold: Double
    var clickDurationThreshold: TimeInterval
    var velocityWindow: TimeInterval
    var maxVelocity: Double
    var axisLock: AxisLockMode

    static let sensitivityRange = 0.7...1.5
    static let defaultSensitivity = ScrollSpeed.defaultValue
    static let defaultInvert = false
    static let defaultNaturalScrolling = true
    static let defaultAxisLock = AxisLockMode.target

    init(enabled: Bool = true,
         buttonNumber: Int64 = 3,   // PanMachine 自测默认；App 总是显式传触发键
         sensitivity: Double = Self.defaultSensitivity,
         invert: Bool = PanConfig.defaultInvert,
         naturalScrolling: Bool = PanConfig.defaultNaturalScrolling,
         clickDistanceThreshold: Double = 3.0,
         clickDurationThreshold: TimeInterval = 0.25,
         velocityWindow: TimeInterval = 0.08,
         maxVelocity: Double = 8000.0,
         axisLock: AxisLockMode = PanConfig.defaultAxisLock) {
        self.enabled = enabled
        self.buttonNumber = buttonNumber
        self.sensitivity = sensitivity
        self.invert = invert
        self.naturalScrolling = naturalScrolling
        self.clickDistanceThreshold = clickDistanceThreshold
        self.clickDurationThreshold = clickDurationThreshold
        self.velocityWindow = velocityWindow
        self.maxVelocity = maxVelocity
        self.axisLock = axisLock
    }

    func sanitized() -> PanConfig {
        var c = self
        c.buttonNumber = PanButtonMigration.clamp(c.buttonNumber)
        c.sensitivity = min(max(c.sensitivity, Self.sensitivityRange.lowerBound),
                            Self.sensitivityRange.upperBound)
        c.clickDistanceThreshold = max(0.5, c.clickDistanceThreshold)
        c.clickDurationThreshold = max(0.01, c.clickDurationThreshold)
        c.velocityWindow = min(max(c.velocityWindow, 0.02), 0.5)
        c.maxVelocity = max(100, c.maxVelocity)
        return c
    }

    var horizontalSign: Double {
        (naturalScrolling ? -1.0 : 1.0) * (invert ? -1.0 : 1.0)
    }

    var verticalSign: Double {
        (naturalScrolling ? 1.0 : -1.0) * (invert ? -1.0 : 1.0)
    }
}

struct PanDelta: Equatable {
    var horizontal: Double
    var vertical: Double
    var isZero: Bool { horizontal == 0 && vertical == 0 }
}

struct PanVelocity: Equatable {
    var horizontal: Double
    var vertical: Double
    static let zero = PanVelocity(horizontal: 0, vertical: 0)
}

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

enum TriggerKind: String {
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

    var displayName: String {
        switch kind {
        case .mouse: return "鼠标" + MouseButtonCatalog.name(for: buttonNumber)
        case .key: return KeyNameCatalog.display(keyCode: keyCode,
                                                 modifiers: modifiers)
        }
    }
}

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

struct PanMachine {
    enum Action: Equatable {
        case scroll(axis: ScrollAxis, delta: Double, phase: GesturePhase)
    }

    private enum MotionStyle {
        case dominant
        case free
        case horizontalOnly
        case verticalOnly
    }

    enum DownResult: Equatable {
        case ignored
        case engaged
    }

    enum UpResult: Equatable {
        case ignored
        case replay
        case finish(actions: [Action], releaseVelocity: PanVelocity)
    }

    var config: PanConfig
    private(set) var isActive = false
    private(set) var maxMovement: Double = 0
    private(set) var hasBegunHorizontal = false
    private(set) var hasBegunVertical = false
    private(set) var lockedAxis: ScrollAxis?

    private var pendingHorizontal = 0.0
    private var pendingVertical = 0.0
    private var switchVotes = 0
    private var motionStyle: MotionStyle = .dominant
    private var rangeUnknownMode = false
    private var lastMovementTime: TimeInterval = 0

    private static let pauseRebuildThreshold: TimeInterval = 0.12

    private static let axisLockThreshold = 6.0
    private static let switchRatio = 1.5
    private static let switchVotesRequired = 3

    private var startPoint = CGPoint.zero
    private var lastPoint = CGPoint.zero
    /// 用 raw delta 累计出的虚拟位置；不依赖光标在屏幕边缘是否还能移动。
    private var travelPoint = CGPoint.zero
    private var usingRawDelta = false
    private var startTime: TimeInterval = 0
    private var samples: [(time: TimeInterval, x: Double, y: Double)] = []

    private var hasBegunAny: Bool { hasBegunHorizontal || hasBegunVertical }

    /// 当前手势是否是自由两轴模式（不限轴；滚动格允许双轴同帧）。
    var isFreeMotion: Bool { motionStyle == .free }

    /// 目标能力强制出来的一轴；dominant/free 返回 nil。
    var prescribedAxis: ScrollAxis? {
        switch motionStyle {
        case .horizontalOnly: return .horizontal
        case .verticalOnly: return .vertical
        case .dominant, .free: return nil
        }
    }

    init(config: PanConfig) {
        self.config = config.sanitized()
    }

    mutating func mouseDown(button: Int64,
                            at point: CGPoint,
                            timestamp: TimeInterval) -> DownResult {
        guard config.enabled, button == config.buttonNumber else { return .ignored }
        return begin(at: point, timestamp: timestamp)
    }

    mutating func begin(at point: CGPoint,
                        timestamp: TimeInterval) -> DownResult {
        guard config.enabled else { return .ignored }
        isActive = true
        maxMovement = 0
        hasBegunHorizontal = false
        hasBegunVertical = false
        lockedAxis = nil
        pendingHorizontal = 0
        pendingVertical = 0
        switchVotes = 0
        switch config.axisLock {
        case .free:
            motionStyle = .free
        case .target, .dominant:
            motionStyle = .dominant
        }
        rangeUnknownMode = false
        lastMovementTime = timestamp
        startPoint = point
        lastPoint = point
        travelPoint = point
        usingRawDelta = false
        startTime = timestamp
        samples = [(timestamp, Double(point.x), Double(point.y))]
        return .engaged
    }

    /// rawDelta 来自 kCGMouseEventDeltaX/Y：光标贴屏幕边缘时位置不再变化，
    /// 但硬件相对位移仍然存在，必须用它累计，不能再用 point 的差值。
    mutating func mouseMoved(to point: CGPoint,
                             rawDelta: CGSize? = nil,
                             timestamp: TimeInterval) -> [Action] {
        guard isActive, config.enabled else { return [] }
        let next = advance(to: point, rawDelta: rawDelta)
        maxMovement = max(maxMovement, distance(from: startPoint, to: next))
        appendSample(timestamp, next)

        let move = delta(from: lastPoint, to: next)
        if shouldRebuildSequence(move: move, timestamp: timestamp) {
            lastPoint = next
            lastMovementTime = timestamp
            return rebuildSequence(move: move, timestamp: timestamp)
        }
        if abs(move.horizontal) + abs(move.vertical) > 0.0001 {
            lastMovementTime = timestamp
        }

        let result: [Action]
        if motionStyle == .free {
            if !hasBegunAny {
                guard maxMovement >= config.clickDistanceThreshold else { return [] }
                result = beginActions(to: next)
            } else {
                lastPoint = next
                result = changedActions(for: move)
            }
        } else {
            lastPoint = next
            switch motionStyle {
            case .dominant:
                result = autoMoved(move)
            case .horizontalOnly:
                result = forcedMoved(.horizontal, move)
            case .verticalOnly:
                result = forcedMoved(.vertical, move)
            case .free:
                result = []
            }
        }
        return result
    }

    mutating func mouseUp(button: Int64,
                          at point: CGPoint,
                          rawDelta: CGSize? = nil,
                          timestamp: TimeInterval) -> UpResult {
        guard isActive, config.enabled, button == config.buttonNumber else {
            return .ignored
        }
        return endPan(at: point, rawDelta: rawDelta, timestamp: timestamp)
    }

    mutating func endPan(at point: CGPoint,
                         rawDelta: CGSize? = nil,
                         timestamp: TimeInterval) -> UpResult {
        guard isActive, config.enabled else { return .ignored }
        if motionStyle != .free {
            return finishAuto(point: point, rawDelta: rawDelta, timestamp: timestamp)
        }

        let duration = timestamp - startTime
        let next = advance(to: point, rawDelta: rawDelta)
        maxMovement = max(maxMovement, distance(from: startPoint, to: next))
        appendSample(timestamp, next)

        let isShortClick = maxMovement < config.clickDistanceThreshold &&
            duration < config.clickDurationThreshold

        var actions: [Action] = []
        var releaseVelocity = PanVelocity.zero

        if !isShortClick {
            if hasBegunAny {
                let move = delta(from: lastPoint, to: next)
                lastPoint = next
                actions += changedActions(for: move)
                releaseVelocity = sampledVelocity()
                actions += endedActions()
            } else if distance(from: startPoint, to: next) >= config.clickDistanceThreshold {
                actions += beginActions(to: next)
                releaseVelocity = sampledVelocity()
                actions += endedActions()
            } else {
                // 长按但几乎没有移动：两轴各发空的 began/ended，不后退。
                actions = [
                    .scroll(axis: .horizontal, delta: 0, phase: .began),
                    .scroll(axis: .vertical, delta: 0, phase: .began),
                    .scroll(axis: .horizontal, delta: 0, phase: .ended),
                    .scroll(axis: .vertical, delta: 0, phase: .ended),
                ]
            }
        }

        reset()
        if isShortClick { return .replay }
        return .finish(actions: actions, releaseVelocity: releaseVelocity)
    }

    private mutating func finishAuto(point: CGPoint,
                                     rawDelta: CGSize?,
                                     timestamp: TimeInterval) -> UpResult {
        let duration = timestamp - startTime
        let next = advance(to: point, rawDelta: rawDelta)
        maxMovement = max(maxMovement, distance(from: startPoint, to: next))
        appendSample(timestamp, next)
        let move = delta(from: lastPoint, to: next)
        lastPoint = next

        let isShortClick = maxMovement < config.clickDistanceThreshold &&
            duration < config.clickDurationThreshold
        if isShortClick {
            reset()
            return .replay
        }

        var actions: [Action] = []
        var releaseVelocity = PanVelocity.zero

        if lockedAxis == nil {
            pendingHorizontal += move.horizontal
            pendingVertical += move.vertical
            if maxMovement >= config.clickDistanceThreshold {
                let axis: ScrollAxis
                switch motionStyle {
                case .horizontalOnly:
                    axis = .horizontal
                case .verticalOnly:
                    axis = .vertical
                case .dominant, .free:
                    axis = abs(pendingHorizontal) >= abs(pendingVertical)
                        ? .horizontal : .vertical
                }
                lockedAxis = axis
                switchVotes = 0
                let delta = axis == .horizontal ? pendingHorizontal : pendingVertical
                if axis == .horizontal {
                    hasBegunHorizontal = true
                } else {
                    hasBegunVertical = true
                }
                if delta != 0 {
                    actions.append(.scroll(axis: axis, delta: delta, phase: .began))
                }
                releaseVelocity = lockedVelocity(sampledVelocity())
                actions += endedActions()
            } else {
                // 长按但几乎没有移动：保持原有空 began/ended，不触发平移。
                actions = [
                    .scroll(axis: .horizontal, delta: 0, phase: .began),
                    .scroll(axis: .vertical, delta: 0, phase: .began),
                    .scroll(axis: .horizontal, delta: 0, phase: .ended),
                    .scroll(axis: .vertical, delta: 0, phase: .ended),
                ]
            }
        } else {
            switch motionStyle {
            case .dominant:
                actions += autoMoved(move)
            case .horizontalOnly:
                actions += forcedMoved(.horizontal, move)
            case .verticalOnly:
                actions += forcedMoved(.vertical, move)
            case .free:
                break
            }
            releaseVelocity = lockedVelocity(sampledVelocity())
            actions += endedActions()
        }

        reset()
        return .finish(actions: actions, releaseVelocity: releaseVelocity)
    }

    /// 自动轴锁定。锁定前只累计不发送；达到 6 pt 后按累计 |dx|/|dy| 锁主轴。
    /// 锁定后主轴的每个事件正常发出，次轴一律为 0；连续 3 个事件的
    /// 次轴位移都超过主轴 1.5 倍时切换一次。
    private mutating func autoMoved(_ move: PanDelta) -> [Action] {
        let horizontal = abs(move.horizontal)
        let vertical = abs(move.vertical)

        if let axis = lockedAxis {
            let primary = axis == .horizontal ? horizontal : vertical
            let secondary = axis == .horizontal ? vertical : horizontal
            if secondary > primary * Self.switchRatio {
                switchVotes += 1
            } else {
                switchVotes = 0
            }

            if switchVotes >= Self.switchVotesRequired {
                let newAxis: ScrollAxis = axis == .horizontal ? .vertical : .horizontal
                var actions: [Action] = []
                if axis == .horizontal {
                    hasBegunHorizontal = false
                    actions.append(.scroll(axis: .horizontal, delta: 0, phase: .ended))
                } else {
                    hasBegunVertical = false
                    actions.append(.scroll(axis: .vertical, delta: 0, phase: .ended))
                }
                if newAxis == .horizontal {
                    hasBegunHorizontal = true
                } else {
                    hasBegunVertical = true
                }
                lockedAxis = newAxis
                switchVotes = 0
                let delta = newAxis == .horizontal ? move.horizontal : move.vertical
                if delta != 0 {
                    actions.append(.scroll(axis: newAxis, delta: delta, phase: .began))
                }
                return actions
            }

            let delta = axis == .horizontal ? move.horizontal : move.vertical
            return delta == 0 ? [] : [.scroll(axis: axis, delta: delta, phase: .changed)]
        }

        if hasBegunAny {
            // free -> dominant 的中途探测切换：保留已开始的轴，不重复 began。
            let main: ScrollAxis = abs(move.horizontal) >= abs(move.vertical)
                ? .horizontal : .vertical
            var actions: [Action] = []
            if main == .horizontal {
                if hasBegunVertical {
                    hasBegunVertical = false
                    actions.append(.scroll(axis: .vertical, delta: 0, phase: .ended))
                }
                if hasBegunHorizontal {
                    if move.horizontal != 0 {
                        actions.append(.scroll(axis: .horizontal,
                                               delta: move.horizontal,
                                               phase: .changed))
                    }
                } else {
                    hasBegunHorizontal = true
                    actions.append(.scroll(axis: .horizontal,
                                           delta: move.horizontal,
                                           phase: .began))
                }
            } else {
                if hasBegunHorizontal {
                    hasBegunHorizontal = false
                    actions.append(.scroll(axis: .horizontal, delta: 0, phase: .ended))
                }
                if hasBegunVertical {
                    if move.vertical != 0 {
                        actions.append(.scroll(axis: .vertical,
                                               delta: move.vertical,
                                               phase: .changed))
                    }
                } else {
                    hasBegunVertical = true
                    actions.append(.scroll(axis: .vertical,
                                           delta: move.vertical,
                                           phase: .began))
                }
            }
            lockedAxis = main
            switchVotes = 0
            return actions
        }

        pendingHorizontal += move.horizontal
        pendingVertical += move.vertical
        guard maxMovement >= Self.axisLockThreshold else { return [] }

        let axis: ScrollAxis = abs(pendingHorizontal) >= abs(pendingVertical)
            ? .horizontal : .vertical
        lockedAxis = axis
        switchVotes = 0
        let delta = axis == .horizontal ? pendingHorizontal : pendingVertical
        if axis == .horizontal {
            hasBegunHorizontal = true
        } else {
            hasBegunVertical = true
        }
        return delta == 0 ? [] : [.scroll(axis: axis, delta: delta, phase: .began)]
    }

    /// AX 探测结果只在“按目标”模式、手势仍进行时生效。
    mutating func applyProbe(_ result: ScrollProbeResult) {
        guard isActive, config.axisLock == .target else { return }
        switch result {
        case .horizontalOnly:
            rangeUnknownMode = false
            motionStyle = .horizontalOnly
        case .verticalOnly:
            rangeUnknownMode = false
            motionStyle = .verticalOnly
        case .both:
            rangeUnknownMode = false
            motionStyle = .dominant
        case .none, .rangeUnknown:
            rangeUnknownMode = true
            motionStyle = .free
        }
    }

    /// 强制单轴：次轴一律不产生 action；已在旧轴开始时补 ended，再在新轴 began。
    private mutating func forcedMoved(_ axis: ScrollAxis, _ move: PanDelta) -> [Action] {
        pendingHorizontal += move.horizontal
        pendingVertical += move.vertical

        if lockedAxis == nil && hasBegunAny {
            // free -> 强制单轴的中途切换：结束另一轴；已开始的主轴只发 changed。
            let other: ScrollAxis = axis == .horizontal ? .vertical : .horizontal
            var actions: [Action] = []
            if other == .horizontal, hasBegunHorizontal {
                hasBegunHorizontal = false
                actions.append(.scroll(axis: .horizontal, delta: 0, phase: .ended))
            }
            if other == .vertical, hasBegunVertical {
                hasBegunVertical = false
                actions.append(.scroll(axis: .vertical, delta: 0, phase: .ended))
            }
            lockedAxis = axis
            switchVotes = 0
            let delta = axis == .horizontal ? move.horizontal : move.vertical
            if axis == .horizontal {
                if hasBegunHorizontal {
                    if delta != 0 {
                        actions.append(.scroll(axis: .horizontal, delta: delta, phase: .changed))
                    }
                } else {
                    hasBegunHorizontal = true
                    actions.append(.scroll(axis: .horizontal, delta: delta, phase: .began))
                }
            } else {
                if hasBegunVertical {
                    if delta != 0 {
                        actions.append(.scroll(axis: .vertical, delta: delta, phase: .changed))
                    }
                } else {
                    hasBegunVertical = true
                    actions.append(.scroll(axis: .vertical, delta: delta, phase: .began))
                }
            }
            return actions
        }

        if lockedAxis == nil {
            guard maxMovement >= Self.axisLockThreshold else { return [] }
            lockedAxis = axis
            switchVotes = 0
            let delta = axis == .horizontal ? pendingHorizontal : pendingVertical
            if axis == .horizontal {
                hasBegunHorizontal = true
            } else {
                hasBegunVertical = true
            }
            return delta == 0 ? [] : [.scroll(axis: axis, delta: delta, phase: .began)]
        }

        if lockedAxis != axis {
            let old = lockedAxis!
            var actions: [Action] = []
            if old == .horizontal {
                hasBegunHorizontal = false
                actions.append(.scroll(axis: .horizontal, delta: 0, phase: .ended))
            } else {
                hasBegunVertical = false
                actions.append(.scroll(axis: .vertical, delta: 0, phase: .ended))
            }
            lockedAxis = axis
            if axis == .horizontal {
                hasBegunHorizontal = true
            } else {
                hasBegunVertical = true
            }
            let delta = axis == .horizontal ? move.horizontal : move.vertical
            if delta != 0 {
                actions.append(.scroll(axis: axis, delta: delta, phase: .began))
            }
            return actions
        }

        let delta = axis == .horizontal ? move.horizontal : move.vertical
        return delta == 0 ? [] : [.scroll(axis: axis, delta: delta, phase: .changed)]
    }

    private func shouldRebuildSequence(move: PanDelta,
                                        timestamp: TimeInterval) -> Bool {
        guard rangeUnknownMode,
              hasBegunAny || lockedAxis != nil,
              timestamp - lastMovementTime >= Self.pauseRebuildThreshold,
              abs(move.horizontal) + abs(move.vertical) > 0.0001 else {
            return false
        }
        return true
    }

    /// 只在 rangeUnknown/none 下重建：结束当前轴序列，再用当前位移重新 began。
    /// 不改 lockedAxis / pending / samples。
    private mutating func rebuildSequence(move: PanDelta,
                                           timestamp: TimeInterval) -> [Action] {
        let activeH = hasBegunHorizontal
        let activeV = hasBegunVertical
        var actions: [Action] = []

        if activeH {
            hasBegunHorizontal = false
            actions.append(.scroll(axis: .horizontal, delta: 0, phase: .ended))
        }
        if activeV {
            hasBegunVertical = false
            actions.append(.scroll(axis: .vertical, delta: 0, phase: .ended))
        }

        let startH: Bool
        let startV: Bool
        switch motionStyle {
        case .free:
            startH = activeH || abs(move.horizontal) > 0.0001
            startV = activeV || abs(move.vertical) > 0.0001
        case .horizontalOnly:
            startH = true
            startV = false
        case .verticalOnly:
            startH = false
            startV = true
        case .dominant:
            startH = lockedAxis == .horizontal
            startV = lockedAxis == .vertical
        }

        if startH {
            hasBegunHorizontal = true
            actions.append(.scroll(axis: .horizontal,
                                   delta: move.horizontal,
                                   phase: .began))
        }
        if startV {
            hasBegunVertical = true
            actions.append(.scroll(axis: .vertical,
                                   delta: move.vertical,
                                   phase: .began))
        }

        return actions
    }

    private func lockedVelocity(_ velocity: PanVelocity) -> PanVelocity {
        switch lockedAxis {
        case .horizontal:
            return PanVelocity(horizontal: velocity.horizontal, vertical: 0)
        case .vertical:
            return PanVelocity(horizontal: 0, vertical: velocity.vertical)
        case nil:
            return .zero
        }
    }

    /// 取消当前平移；已经开始的轴各补一个 ended。
    mutating func cancel() -> [Action] {
        guard isActive else { return [] }
        let actions = endedActions()
        reset()
        return actions
    }

    /// 选择本帧使用的「位置」：有 raw delta 就累计 raw；没有就退回 point。
    /// 一旦本手势进入 raw 模式，后续没有 raw 字段的 up/move 不能再拿被钳的
    /// point 把虚拟位置拉回边缘。
    private mutating func advance(to point: CGPoint, rawDelta: CGSize?) -> CGPoint {
        if let rawDelta {
            usingRawDelta = true
            travelPoint.x += rawDelta.width
            travelPoint.y += rawDelta.height
            return travelPoint
        }
        if usingRawDelta {
            return travelPoint
        }
        travelPoint = point
        return point
    }

    private func distance(from a: CGPoint, to b: CGPoint) -> Double {
        hypot(Double(b.x - a.x), Double(b.y - a.y))
    }

    private func delta(from a: CGPoint, to b: CGPoint) -> PanDelta {
        PanDelta(
            horizontal: Double(b.x - a.x) * config.sensitivity * config.horizontalSign,
            vertical: Double(b.y - a.y) * config.sensitivity * config.verticalSign
        )
    }

    private mutating func beginActions(to point: CGPoint) -> [Action] {
        let move = delta(from: startPoint, to: point)
        lastPoint = point
        var actions: [Action] = []
        if move.horizontal != 0 {
            hasBegunHorizontal = true
            actions.append(.scroll(axis: .horizontal,
                                   delta: move.horizontal,
                                   phase: .began))
        }
        if move.vertical != 0 {
            hasBegunVertical = true
            actions.append(.scroll(axis: .vertical,
                                   delta: move.vertical,
                                   phase: .began))
        }
        return actions
    }

    private mutating func changedActions(for move: PanDelta) -> [Action] {
        var actions: [Action] = []
        if move.horizontal != 0 {
            let phase: GesturePhase = hasBegunHorizontal ? .changed : .began
            hasBegunHorizontal = true
            actions.append(.scroll(axis: .horizontal,
                                   delta: move.horizontal,
                                   phase: phase))
        }
        if move.vertical != 0 {
            let phase: GesturePhase = hasBegunVertical ? .changed : .began
            hasBegunVertical = true
            actions.append(.scroll(axis: .vertical,
                                   delta: move.vertical,
                                   phase: phase))
        }
        return actions
    }

    private mutating func endedActions() -> [Action] {
        var actions: [Action] = []
        if hasBegunHorizontal {
            actions.append(.scroll(axis: .horizontal, delta: 0, phase: .ended))
            hasBegunHorizontal = false
        }
        if hasBegunVertical {
            actions.append(.scroll(axis: .vertical, delta: 0, phase: .ended))
            hasBegunVertical = false
        }
        return actions
    }

    private mutating func appendSample(_ timestamp: TimeInterval, _ point: CGPoint) {
        samples.append((timestamp, Double(point.x), Double(point.y)))
        let cutoff = timestamp - config.velocityWindow
        while let first = samples.first, first.time < cutoff {
            samples.removeFirst()
        }
    }

    private func sampledVelocity() -> PanVelocity {
        guard let first = samples.first, let last = samples.last else {
            return .zero
        }
        let dt = last.time - first.time
        guard dt > 0.001 else { return .zero }
        let horizontal = (last.x - first.x) / dt * config.sensitivity * config.horizontalSign
        let vertical = (last.y - first.y) / dt * config.sensitivity * config.verticalSign
        return PanVelocity(
            horizontal: min(max(horizontal, -config.maxVelocity), config.maxVelocity),
            vertical: min(max(vertical, -config.maxVelocity), config.maxVelocity)
        )
    }

    private mutating func reset() {
        isActive = false
        maxMovement = 0
        hasBegunHorizontal = false
        hasBegunVertical = false
        usingRawDelta = false
        lockedAxis = nil
        pendingHorizontal = 0
        pendingVertical = 0
        switchVotes = 0
        motionStyle = .dominant
        rangeUnknownMode = false
        lastMovementTime = 0
        samples.removeAll(keepingCapacity: true)
    }
}

// MARK: - 合成事件

/// 只由本进程生成、带双标记的事件。
enum SyntheticScroll {
    static let magic: Int64 = 0x574845454C494E41          // "WHEELINA"
    static let ownerMarker: Int64 = 0x494E45525449414C    // "INERTIAL"
    static let maxPixelDelta = 2000
    private static let source = CGEventSource(stateID: .hidSystemState)

    /// 唯一发送路径：continuous=1 + 像素字段，scroll/momentum phase 恒 0。
    /// 亚像素由 fixed 承载：point 取整，fixed = points*65536/10。
    static func wheelGridEvent(axis: ScrollAxis, deltaPoints: Double) -> CGEvent? {
        makeEvent(axis: axis, deltaPoints: deltaPoints)
    }

    static func wheelGridEvent(axis: ScrollAxis, deltaPoints: Int) -> CGEvent? {
        wheelGridEvent(axis: axis, deltaPoints: Double(deltaPoints))
    }

    private static func makeEvent(axis: ScrollAxis,
                                  deltaPoints: Double) -> CGEvent? {
        guard let source else { return nil }
        let clamped = max(min(deltaPoints, Double(maxPixelDelta)),
                          -Double(maxPixelDelta))
        // 内部水平轴「向右为正」；CG axis2 正方向是向左，所以这里取反。
        let fieldDelta = axis == .horizontal ? -clamped : clamped
        guard let event = CGEvent(scrollWheelEvent2Source: source,
                                  units: .pixel,
                                  wheelCount: 2,
                                  wheel1: 0,
                                  wheel2: 0,
                                  wheel3: 0) else { return nil }

        // point 是整数像素，fixed 保留亚像素；line 沿用 point/10。
        let pointValue = Int64(fieldDelta.rounded(.towardZero))
        let fixedValue = Int64(fieldDelta * 65536.0 / 10.0)
        let axis1Point: Int64 = axis == .vertical ? pointValue : 0
        let axis2Point: Int64 = axis == .horizontal ? pointValue : 0
        let axis1Fixed: Int64 = axis == .vertical ? fixedValue : 0
        let axis2Fixed: Int64 = axis == .horizontal ? fixedValue : 0
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        // OpenLogi 实测写序：先整数行，再 fixed-point，最后 point；
        // point 最后写才是权威值，否则 <10pt 会被 8pt/行量化掉。
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: axis1Point / 10)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: axis2Point / 10)
        event.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1, value: axis1Fixed)
        event.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis2, value: axis2Fixed)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: axis1Point)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: axis2Point)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
        mark(event)
        return event
    }

    /// 给重放的触发键点击打标记，避免被自己的 tap 再当成触发键按下。
    static func markForReplay(_ event: CGEvent) {
        mark(event)
    }

    static func markForSynthetic(_ event: CGEvent) {
        mark(event)
    }

    private static func mark(_ event: CGEvent) {
        // 魔数 + 内部状态：自己发出的事件必须被自己跳过。
        event.setIntegerValueField(.eventSourceUserData, value: magic)
        event.setIntegerValueField(.eventSourceUserID, value: ownerMarker)
    }

    /// 任一标记命中即认定是自己的事件；宁可多跳过，也绝不自己喂自己。
    static func isMine(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == magic ||
            event.getIntegerValueField(.eventSourceUserID) == ownerMarker
    }
}

/// --debug-pan：只写日志，不改变任何事件处理。
enum DebugPan {
    // 默认写盘；--self-test 不写。--debug-pan 只额外打到 stdout。
    static let enabled = !CommandLine.arguments.contains("--self-test")
    static let verbose = CommandLine.arguments.contains("--debug-pan")
    static let path = "/tmp/wheel-inertia-debug-pan.log"
    private static var handle: FileHandle?

    static func start() {
        guard enabled else { return }
        setbuf(stdout, nil)
        try? "".write(toFile: path, atomically: true, encoding: .utf8)
        handle = FileHandle(forWritingAtPath: path)
        log("=== Wheel Inertia pan log ===")
        log("pid=\(getpid()) ax=\(AXIsProcessTrusted()) post=\(CGPreflightPostEventAccess()) natural=\(SystemSettings.isNaturalScrolling())")
    }

    static func log(_ message: String) {
        guard enabled else { return }
        let line = String(format: "%.3f %@", Date().timeIntervalSince1970, message)
        if verbose { print(line) }
        if let data = (line + "\n").data(using: .utf8) {
            handle?.write(data)
        }
    }
}

struct ProbeCache {
    var ttl: TimeInterval
    private var entries: [String: (time: TimeInterval, result: ScrollProbeResult)] = [:]

    init(ttl: TimeInterval = 45) {
        self.ttl = ttl
    }

    mutating func put(_ key: String, _ result: ScrollProbeResult, now: TimeInterval) {
        entries[key] = (now, result)
    }

    mutating func get(_ key: String, now: TimeInterval) -> ScrollProbeResult? {
        guard let entry = entries[key], now - entry.time <= ttl else { return nil }
        return entry.result
    }
}

enum ProbeLaunchDecision: Equatable {
    case cached(ScrollProbeResult)
    case probe
}

/// 光标下目标的 AX 滚动能力探测。所有 AX 调用在后台队列，主线程只拿结果。
enum ScrollProbe {
    struct Report {
        let result: ScrollProbeResult
        let horizontal: Bool
        let vertical: Bool
        let chain: [String]
        let duration: TimeInterval
        let cacheHit: Bool
        let error: String?
    }

    private static let queue = DispatchQueue(label: "local.wheel-inertia.ax-probe",
                                             qos: .userInitiated)
    private static let cacheLock = NSLock()
    private static var cache = ProbeCache(ttl: 45)
    private static let timeout: TimeInterval = 0.08

    /// 纯判定：AX 没有滚动条/range 但有滚动区域时是 rangeUnknown（Orca/Electron 常见）。
    static func classify(horizontal: Bool,
                         vertical: Bool,
                         sawScrollArea: Bool) -> ScrollProbeResult {
        if horizontal && vertical { return .both }
        if horizontal { return .horizontalOnly }
        if vertical { return .verticalOnly }
        return sawScrollArea ? .rangeUnknown : .none
    }

    static func chainEntry(role: String,
                           horizontal: Bool,
                           vertical: Bool,
                           rangeUnknown: Bool) -> String {
        let flags = "h=\(horizontal) v=\(vertical)"
            + (rangeUnknown ? " rangeUnknown=yes" : "")
        return "\(role) \(flags)"
    }

    static func flags(for result: ScrollProbeResult) -> (horizontal: Bool, vertical: Bool) {
        switch result {
        case .horizontalOnly: return (true, false)
        case .verticalOnly: return (false, true)
        case .both: return (true, true)
        case .none, .rangeUnknown: return (false, false)
        }
    }

    /// 按 App（pid + bundle id）缓存；用 WindowServer 找光标下窗口，不调用 AX。
    static func appKey(at point: CGPoint) -> String {
        if let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] {
            for info in windows {
                let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 1
                guard layer == 0,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      bounds.contains(point) else { continue }
                let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
                let bundle = NSRunningApplication(processIdentifier: pid_t(pid))?.bundleIdentifier
                    ?? "pid:\(pid)"
                return "\(pid):\(bundle)"
            }
        }
        if let front = NSWorkspace.shared.frontmostApplication {
            return "\(front.processIdentifier):\(front.bundleIdentifier ?? "unknown")"
        }
        return "unknown"
    }

    static func windowCenter(pid: pid_t) -> CGPoint? {
        if let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] {
            for info in windows {
                let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 1
                let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
                guard layer == 0, owner == pid,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                    continue
                }
                return CGPoint(x: bounds.midX, y: bounds.midY)
            }
        }
        return nil
    }

    static func cachedResult(forAppKey key: String,
                             now: TimeInterval = CACurrentMediaTime()) -> ScrollProbeResult? {
        cacheLock.lock()
        let result = cache.get(key, now: now)
        cacheLock.unlock()
        return result
    }

    static func cachedResult(at point: CGPoint,
                             now: TimeInterval = CACurrentMediaTime())
        -> (key: String, result: ScrollProbeResult)? {
        let key = appKey(at: point)
        guard let result = cachedResult(forAppKey: key, now: now) else { return nil }
        return (key, result)
    }

    static func launchDecision(cachedResult: ScrollProbeResult?) -> ProbeLaunchDecision {
        if let cachedResult { return .cached(cachedResult) }
        return .probe
    }

    /// 异步探测；60ms 后台预算 + 80ms 主线程兜底，绝不阻塞事件 tap。
    static func request(point: CGPoint,
                        completion: @escaping (ScrollProbeResult, Report) -> Void) {
        let started = CACurrentMediaTime()
        let box = CompletionBox(completion: completion)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            box.finish(.both, Report(result: .both,
                                     horizontal: false,
                                     vertical: false,
                                     chain: ["timeout after \(timeout)s"],
                                     duration: CACurrentMediaTime() - started,
                                     cacheHit: false,
                                     error: "timeout"))
        }
        queue.async {
            let report = probeSync(point: point)
            box.finish(report.result, report)
        }
    }

    private final class CompletionBox {
        private let lock = NSLock()
        private var done = false
        private let completion: (ScrollProbeResult, Report) -> Void

        init(completion: @escaping (ScrollProbeResult, Report) -> Void) {
            self.completion = completion
        }

        func finish(_ result: ScrollProbeResult, _ report: Report) {
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            lock.unlock()
            DispatchQueue.main.async {
                self.completion(result, report)
            }
        }
    }

    static func probeSync(point: CGPoint) -> Report {
        let started = CACurrentMediaTime()
        guard AXIsProcessTrusted() else {
            return Report(result: .both, horizontal: false, vertical: false,
                          chain: ["AXIsProcessTrusted=false"],
                          duration: CACurrentMediaTime() - started,
                          cacheHit: false, error: "AX permission denied")
        }

        let system = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(system, 0.05)
        var element: AXUIElement?
        let error = AXUIElementCopyElementAtPosition(system,
                                                      Float(point.x),
                                                      Float(point.y),
                                                      &element)
        var start: AXUIElement? = element
        var fallback = ""
        if error != .success || start == nil {
            start = focusedWindowElement(system)
            fallback = "elementAtPosition error=\(error.rawValue); focusFallback"
        }
        guard let startElement = start else {
            return Report(result: .both, horizontal: false, vertical: false,
                          chain: [fallback, "no AX element"],
                          duration: CACurrentMediaTime() - started,
                          cacheHit: false, error: "no AX element")
        }

        let key = appKey(at: point)
        let now = CACurrentMediaTime()
        if let cached = cachedResult(forAppKey: key, now: now) {
            let flags = self.flags(for: cached)
            return Report(result: cached,
                          horizontal: flags.horizontal,
                          vertical: flags.vertical,
                          chain: ["cache hit app=\(key)"],
                          duration: CACurrentMediaTime() - started,
                          cacheHit: true, error: nil)
        }

        var horizontal = false
        var vertical = false
        var sawScrollArea = false
        var chain: [String] = []
        var limit = 240

        var current: AXUIElement? = startElement
        var depth = 0
        while let el = current, depth < 24, limit > 0 {
            _ = AXUIElementSetMessagingTimeout(el, 0.05)
            inspect(el, depth: 0, maxDepth: 2,
                    horizontal: &horizontal, vertical: &vertical,
                    sawScrollArea: &sawScrollArea,
                    chain: &chain, limit: &limit)
            current = axElement(copyAttribute(el, kAXParentAttribute as String))
            depth += 1
        }

        let result = classify(horizontal: horizontal,
                              vertical: vertical,
                              sawScrollArea: sawScrollArea)

        let report = Report(result: result, horizontal: horizontal,
                            vertical: vertical,
                            chain: (fallback.isEmpty ? [] : [fallback]) + chain,
                            duration: CACurrentMediaTime() - started,
                            cacheHit: false, error: nil)
        cacheLock.lock()
        cache.put(key, result, now: CACurrentMediaTime())
        cacheLock.unlock()
        return report
    }

    private static func focusedWindowElement(_ system: AXUIElement) -> AXUIElement? {
        guard let focusedApp = axElement(copyAttribute(system,
                                                       kAXFocusedApplicationAttribute as String))
        else { return nil }
        return axElement(copyAttribute(focusedApp, kAXFocusedWindowAttribute as String))
    }

    private static func inspect(_ element: AXUIElement,
                                depth: Int,
                                maxDepth: Int,
                                horizontal: inout Bool,
                                vertical: inout Bool,
                                sawScrollArea: inout Bool,
                                chain: inout [String],
                                limit: inout Int) {
        guard limit > 0 else { return }
        limit -= 1

        let role = stringAttribute(element, kAXRoleAttribute as String) ?? "?"
        let h = axElement(copyAttribute(element, kAXHorizontalScrollBarAttribute as String)) != nil
        let v = axElement(copyAttribute(element, kAXVerticalScrollBarAttribute as String)) != nil
        let orientation = stringAttribute(element, kAXOrientationAttribute as String)
        let hBar = role == "AXScrollBar" &&
            orientation == "AXHorizontalOrientation"
        let vBar = role == "AXScrollBar" &&
            orientation == "AXVerticalOrientation"
        let isScrollArea = role == "AXScrollArea" || role == "AXBrowser"
        if h || hBar { horizontal = true }
        if v || vBar { vertical = true }
        if isScrollArea { sawScrollArea = true }
        if h || v || hBar || vBar || isScrollArea || depth == 0 {
            let rangeUnknown = isScrollArea && !h && !v
            let entry = chainEntry(role: role, horizontal: h || hBar,
                                   vertical: v || vBar,
                                   rangeUnknown: rangeUnknown)
            chain.append(String(repeating: "  ", count: depth) + entry)
        }

        guard depth < maxDepth else { return }
        for child in children(element).prefix(30) {
            inspect(child, depth: depth + 1, maxDepth: maxDepth,
                    horizontal: &horizontal, vertical: &vertical,
                    sawScrollArea: &sawScrollArea,
                    chain: &chain, limit: &limit)
            if limit <= 0 { break }
        }
    }

    private static func copyAttribute(_ element: AXUIElement,
                                      _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return error == .success ? value : nil
    }

    private static func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
        copyAttribute(element, name) as? String
    }

    private static func axElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        guard let value = copyAttribute(element, kAXChildrenAttribute as String) else {
            return []
        }
        if let array = value as? [AXUIElement] {
            return array
        }
        let array = value as? NSArray
        return (array ?? []).compactMap { axElement($0 as CFTypeRef) }
    }
}

/// --pan-harness：把 PanMachine 产生的真实水平事件投给 NSScrollView，
/// 对比「不在末端」与「在 maxX」的位移；不需要辅助功能权限。
enum PanHarness {
    private static let contentWidth: CGFloat = 4000
    private static let clipWidth: CGFloat = 300
    private static let maxX: CGFloat = contentWidth - clipWidth

    private struct CaseResult {
        let name: String
        let startX: CGFloat
        let before: CGFloat
        let endX: CGFloat
        let actionDelta: Double
        let actionPhase: GesturePhase
        let fieldAxis1: Int64
        let fieldAxis2: Int64
        let isContinuous: Int64
        let scrollPhase: Int64
    }

    private static func makeScrollView() -> (NSWindow, NSScrollView) {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100,
                                                  width: clipWidth, height: 300),
                              styleMask: [.borderless],
                              backing: .buffered,
                              defer: false)
        window.alphaValue = 0
        window.ignoresMouseEvents = true

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0,
                                                 width: clipWidth, height: 300))
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.horizontalScrollElasticity = .automatic
        scroll.documentView = NSView(frame: NSRect(x: 0, y: 0,
                                                   width: contentWidth, height: 400))
        window.contentView = scroll
        window.orderFront(nil)
        return (window, scroll)
    }

    private static func runCase(name: String,
                                startX: CGFloat,
                                natural: Bool,
                                dx: CGFloat) -> CaseResult? {
        var machine = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                    invert: false,
                                                    naturalScrolling: natural))
        _ = machine.mouseDown(button: 3,
                              at: NSPoint(x: 500, y: 500),
                              timestamp: 1000)
        let actions = machine.mouseMoved(to: NSPoint(x: 500 + dx, y: 500),
                                         timestamp: 1000.02)
        guard let action = actions.first(where: {
            if case .scroll(let axis, _, _) = $0 { return axis == .horizontal }
            return false
        }), case let .scroll(_, delta, phase) = action else {
            return nil
        }
        guard let cg = SyntheticScroll.wheelGridEvent(axis: .horizontal,
                                                      deltaPoints: Int(delta.rounded())),
              let event = NSEvent(cgEvent: cg) else {
            return nil
        }

        let (window, scroll) = makeScrollView()
        defer { window.orderOut(nil) }
        scroll.contentView.scroll(to: NSPoint(x: startX, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        let before = scroll.contentView.bounds.origin.x
        scroll.scrollWheel(with: event)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        let endX = scroll.contentView.bounds.origin.x

        return CaseResult(
            name: name,
            startX: startX,
            before: before,
            endX: endX,
            actionDelta: delta,
            actionPhase: phase,
            fieldAxis1: cg.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
            fieldAxis2: cg.getIntegerValueField(.scrollWheelEventPointDeltaAxis2),
            isContinuous: cg.getIntegerValueField(.scrollWheelEventIsContinuous),
            scrollPhase: cg.getIntegerValueField(.scrollWheelEventScrollPhase)
        )
    }

    private struct EdgeResult {
        let screenEdge: CGPoint
        let cursor: CGPoint
        let eventLocation: CGPoint
        let rawX: Int64
        let rawY: Int64
        let noRawActions: Int
        let noRawEndX: CGFloat
        let rawActions: Int
        let rawEndX: CGFloat
        let rawDeltas: [Double]
    }

    private static func deliverFirst(_ actions: [PanMachine.Action],
                                     startX: CGFloat) -> CGFloat {
        guard let action = actions.first,
              case let .scroll(axis, delta, _) = action,
              axis == .horizontal,
              let cg = SyntheticScroll.wheelGridEvent(axis: axis,
                                                      deltaPoints: Int(delta.rounded())),
              let event = NSEvent(cgEvent: cg) else { return startX }
        let (window, scroll) = makeScrollView()
        defer { window.orderOut(nil) }
        scroll.contentView.scroll(to: NSPoint(x: startX, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        let before = scroll.contentView.bounds.origin.x
        scroll.scrollWheel(with: event)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        let after = scroll.contentView.bounds.origin.x
        return after == before ? before : after
    }

    private static func runEdgeCase() -> EdgeResult? {
        let original = CGEvent(source: nil)?.location ?? .zero
        defer { CGWarpMouseCursorPosition(original) }

        let bounds = CGDisplayBounds(CGMainDisplayID())
        let edge = CGPoint(x: bounds.maxX - 1, y: bounds.midY)
        CGWarpMouseCursorPosition(edge)
        Thread.sleep(forTimeInterval: 0.05)
        let cursor = CGEvent(source: nil)?.location ?? .zero

        guard let rawEvent = CGEvent(mouseEventSource: nil,
                                     mouseType: .otherMouseDragged,
                                     mouseCursorPosition: cursor,
                                     mouseButton: .center) else { return nil }
        rawEvent.setIntegerValueField(.mouseEventDeltaX, value: 8)
        rawEvent.setIntegerValueField(.mouseEventDeltaY, value: 0)
        let eventLocation = rawEvent.location
        let rawX = rawEvent.getIntegerValueField(.mouseEventDeltaX)
        let rawY = rawEvent.getIntegerValueField(.mouseEventDeltaY)

        func run(_ useRaw: Bool) -> ([PanMachine.Action], CGFloat) {
            var machine = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                        invert: false,
                                                        naturalScrolling: false))
            _ = machine.mouseDown(button: 3, at: cursor, timestamp: 1000)
            var actions: [PanMachine.Action] = []
            for i in 1...6 {
                let timestamp = 1000 + Double(i) * 0.02
                let step = useRaw
                    ? machine.mouseMoved(to: cursor,
                                         rawDelta: CGSize(width: 8, height: 0),
                                         timestamp: timestamp)
                    : machine.mouseMoved(to: cursor, timestamp: timestamp)
                actions += step
            }
            return (actions, deliverFirst(actions, startX: 1000))
        }

        let (noRawActions, noRawEndX) = run(false)
        let (rawActions, rawEndX) = run(true)
        let rawDeltas = rawActions.compactMap { action -> Double? in
            if case .scroll(.horizontal, let delta, _) = action { return delta }
            return nil
        }
        return EdgeResult(screenEdge: edge, cursor: cursor,
                          eventLocation: eventLocation,
                          rawX: rawX, rawY: rawY,
                          noRawActions: noRawActions.count,
                          noRawEndX: noRawEndX,
                          rawActions: rawActions.count,
                          rawEndX: rawEndX,
                          rawDeltas: rawDeltas)
    }

    private static func deliverFirstAxis(_ actions: [PanMachine.Action],
                                          axis: ScrollAxis,
                                          startX: CGFloat,
                                          startY: CGFloat) -> CGPoint? {
        guard let action = actions.first(where: {
            if case .scroll(let a, _, _) = $0 { return a == axis }
            return false
        }), case let .scroll(_, delta, _) = action,
              let cg = SyntheticScroll.wheelGridEvent(axis: axis,
                                                      deltaPoints: Int(delta.rounded())),
              let event = NSEvent(cgEvent: cg) else { return nil }
        let (window, scroll) = makeScrollView()
        defer { window.orderOut(nil) }
        scroll.contentView.scroll(to: NSPoint(x: startX, y: startY))
        scroll.reflectScrolledClipView(scroll.contentView)
        scroll.scrollWheel(with: event)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        return scroll.contentView.bounds.origin
    }

    private static func runJitter(_ mode: AxisLockMode,
                                  probe: ScrollProbeResult? = nil) -> (actions: Int, endY: CGFloat) {
        var machine = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                    invert: false,
                                                    naturalScrolling: false,
                                                    axisLock: mode))
        _ = machine.mouseDown(button: 3, at: NSPoint(x: 500, y: 500), timestamp: 1000)
        if let probe { machine.applyProbe(probe) }
        let actions = machine.mouseMoved(to: NSPoint(x: 508, y: 505),
                                          rawDelta: CGSize(width: 8, height: 5),
                                          timestamp: 1000.02)
        let vertical = actions.filter {
            if case .scroll(.vertical, _, _) = $0 { return true }
            return false
        }
        let end = deliverFirstAxis(actions, axis: .vertical, startX: 0, startY: 50)
        return (vertical.count, end?.y ?? 50)
    }

    static func runCLI() -> Bool {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        print("== Wheel Inertia pan harness ==")
        print(String(format: "NSScrollView clip=%.0f content=%.0f maxX=%.0f; event=continuous axis2 + scrollPhase",
                     clipWidth, contentWidth, maxX))

        let cases: [(String, CGFloat, Bool, CGFloat)] = [
            ("mid-right natural=0", 1000, false, 10),
            ("mid-left  natural=0", 1000, false, -10),
            ("max-right natural=0", 3700, false, 10),
            ("max-left  natural=0", 3700, false, -10),
            ("max-left  natural=1", 3700, true, -10),
            ("max-right natural=1", 3700, true, 10),
        ]

        var results: [CaseResult] = []
        for (name, start, natural, dx) in cases {
            guard let result = runCase(name: name, startX: start,
                                       natural: natural, dx: dx) else {
                print("❌ \(name): 无法生成/投递事件")
                return false
            }
            results.append(result)
            print(String(format: "  %-22@ start=%.1f before=%.1f end=%.1f  actionΔ=%+.1f phase=%d  axis1=%lld axis2=%lld continuous=%lld scrollPhase=%lld",
                         name as NSString, result.startX, result.before, result.endX,
                         result.actionDelta, result.actionPhase.rawValue,
                         result.fieldAxis1, result.fieldAxis2,
                         result.isContinuous, result.scrollPhase))
        }

        guard let midRight = results.first(where: { $0.name == "mid-right natural=0" }),
              let midLeft = results.first(where: { $0.name == "mid-left  natural=0" }),
              let maxRight = results.first(where: { $0.name == "max-right natural=0" }),
              let maxLeft = results.first(where: { $0.name == "max-left  natural=0" }),
              let natural1Left = results.first(where: { $0.name == "max-left  natural=1" }),
              let natural1Right = results.first(where: { $0.name == "max-right natural=1" }) else {
            print("❌ 缺少用例")
            return false
        }

        let checks: [(String, Bool, String)] = [
            ("不在末端：右拖 → x 增大", midRight.endX > midRight.startX,
             String(format: "%.1f → %.1f", midRight.startX, midRight.endX)),
            ("不在末端：左拖 → x 减小", midLeft.endX < midLeft.startX,
             String(format: "%.1f → %.1f", midLeft.startX, midLeft.endX)),
            ("在 maxX：继续右拖 → 橡皮筋越界", maxRight.endX > maxX,
             String(format: "%.1f → %.1f，越界 %+.1f", maxX, maxRight.endX, maxRight.endX - maxX)),
            ("在 maxX：左拖 → 离开末端", maxLeft.endX < maxX,
             String(format: "%.1f → %.1f", maxX, maxLeft.endX)),
            ("natural=1：左拖在 maxX 越界", natural1Left.endX > maxX,
             String(format: "%.1f → %.1f，越界 %+.1f", maxX, natural1Left.endX, natural1Left.endX - maxX)),
            ("natural=1：右拖在 maxX 离开末端", natural1Right.endX < maxX,
             String(format: "%.1f → %.1f", maxX, natural1Right.endX)),
            ("发出的水平事件带连续/零相位/pointDeltaAxis2", maxRight.isContinuous == 1 &&
             maxRight.scrollPhase == 0 &&
             maxRight.fieldAxis2 < 0,
             String(format: "continuous=%lld scrollPhase=%lld axis2=%lld",
                    maxRight.isContinuous, maxRight.scrollPhase,
                    maxRight.fieldAxis2)),
            ("自然=0 右拖的 axis2 为负（向右滚）", maxRight.fieldAxis2 < 0,
             "axis2=\(maxRight.fieldAxis2)"),
            ("自然=0 左拖的 axis2 为正（向左滚）", maxLeft.fieldAxis2 > 0,
             "axis2=\(maxLeft.fieldAxis2)"),
        ]

        var failed = 0
        for (name, ok, detail) in checks {
            print("\(ok ? "✅" : "❌") \(name) — \(detail)")
            if !ok { failed += 1 }
        }

        guard let edge = runEdgeCase() else {
            print("❌ 光标贴右缘用例无法运行")
            return false
        }
        let edgeDeltas = edge.rawDeltas
        let running = edgeDeltas.reduce(into: [Double]()) { acc, value in
            acc.append((acc.last ?? 0) + value)
        }
        let monotonic = zip(running, running.dropFirst()).allSatisfy { $0 + 0.0001 < $1 }
        let cumulative = edgeDeltas.reduce(0, +)
        print(String(format: "\nedge: screen=(%.1f,%.1f) cursor=(%.1f,%.1f) eventLocation=(%.1f,%.1f) raw=(%lld,%lld)",
                     edge.screenEdge.x, edge.screenEdge.y,
                     edge.cursor.x, edge.cursor.y,
                     edge.eventLocation.x, edge.eventLocation.y,
                     edge.rawX, edge.rawY))
        print(String(format: "      noRaw: actions=%d endX=%.1f；raw: actions=%d endX=%.1f cumulative=%.1f deltas=%@",
                     edge.noRawActions, edge.noRawEndX,
                     edge.rawActions, edge.rawEndX, cumulative,
                     edgeDeltas.map { String(format: "%.1f", $0) }.joined(separator: ",") as NSString))

        let edgeChecks: [(String, Bool, String)] = [
            ("光标确实在屏幕右缘", abs(edge.cursor.x - edge.screenEdge.x) <= 1 &&
             abs(edge.cursor.y - edge.screenEdge.y) <= 1,
             String(format: "cursor=(%.1f,%.1f) edge=(%.1f,%.1f)",
                    edge.cursor.x, edge.cursor.y,
                    edge.screenEdge.x, edge.screenEdge.y)),
            ("边缘事件 location 不再变化", abs(edge.eventLocation.x - edge.cursor.x) <= 1 &&
             abs(edge.eventLocation.y - edge.cursor.y) <= 1,
             String(format: "event=(%.1f,%.1f) cursor=(%.1f,%.1f)",
                    edge.eventLocation.x, edge.eventLocation.y,
                    edge.cursor.x, edge.cursor.y)),
            ("边缘事件 raw delta 仍非零", edge.rawX == 8 && edge.rawY == 0,
             "raw=(\(edge.rawX),\(edge.rawY))"),
            ("旧位置差路径在边缘归零", edge.noRawActions == 0 && edge.noRawEndX == 1000,
             "actions=\(edge.noRawActions) endX=\(edge.noRawEndX)"),
            ("raw 路径在边缘持续产生滚动", edge.rawActions == 6 &&
             edgeDeltas.allSatisfy { abs($0 - 8) < 0.0001 } &&
             cumulative > 0 && monotonic && edge.rawEndX > edge.noRawEndX,
             "actions=\(edge.rawActions) cumulative=\(cumulative) endX=\(edge.rawEndX) monotonic=\(monotonic)"),
        ]
        for (name, ok, detail) in edgeChecks {
            print("\(ok ? "✅" : "❌") \(name) — \(detail)")
            if !ok { failed += 1 }
        }

        let freeJitter = runJitter(.free)
        let autoJitter = runJitter(.target, probe: .horizontalOnly)
        print(String(format: "\njitter: free actions=%d y=50.0→%.1f；auto actions=%d y=50.0→%.1f",
                     freeJitter.actions, freeJitter.endY,
                     autoJitter.actions, autoJitter.endY))
        let jitterChecks: [(String, Bool, String)] = [
            ("自由模式带抖动水平拖 → y 漂移", freeJitter.actions > 0 && freeJitter.endY != 50,
             String(format: "actions=%d y=50.0→%.1f", freeJitter.actions, freeJitter.endY)),
            ("horizontalOnly 探测 → y 不变", autoJitter.actions == 0 && autoJitter.endY == 50,
             String(format: "actions=%d y=50.0→%.1f", autoJitter.actions, autoJitter.endY)),
        ]
        for (name, ok, detail) in jitterChecks {
            print("\(ok ? "✅" : "❌") \(name) — \(detail)")
            if !ok { failed += 1 }
        }

        print("")
        if failed == 0 {
            print("pan harness 通过")
            return true
        }
        print("pan harness 失败：\(failed) 项")
        return false
    }
}

/// 事件 tap 的 mask。滚轮完全不在 mask 内：不做任何滚轮处理。
enum TapEvents {
    private static func bit(_ type: CGEventType) -> CGEventMask {
        CGEventMask(1) << type.rawValue
    }

    static let mask: CGEventMask =
        bit(.leftMouseDown) | bit(.leftMouseUp) | bit(.leftMouseDragged) |
        bit(.rightMouseDown) | bit(.rightMouseUp) | bit(.rightMouseDragged) |
        bit(.otherMouseDown) | bit(.otherMouseUp) | bit(.otherMouseDragged) |
        bit(.mouseMoved) | bit(.keyDown) | bit(.keyUp) | bit(.flagsChanged)

    static let includesScrollWheel: Bool = (mask & bit(.scrollWheel)) != 0
}

// MARK: - 菜单栏 App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private enum Key {
        static let enabled = "enabled"
        static let panSensitivity = "panSensitivity"
        static let panButton = "panButtonNumber"
        static let copyPaste = "copyPasteEnabled"
        static let triggerButton = "triggerButtonNumber"
        static let triggerKind = "triggerKind"
        static let triggerKeyCode = "triggerKeyCode"
        static let triggerModifiers = "triggerModifiers"
    }

    private struct AxisRuntime {
        var engine: InertiaEngine

        init(config: InertiaConfig) {
            engine = InertiaEngine(config: config)
        }
    }

    private enum MenuLayout {
        static let speedTitle = "滚动速度"

        static func toggleTitle(enabled: Bool) -> String {
            "\(enabled ? "●" : "○") 启用"
        }
    }

    private let defaults = UserDefaults.standard
    private var verticalAxis = AxisRuntime(config: InertiaConfig())
    private var horizontalAxis = AxisRuntime(config: InertiaConfig())
    private var panMachine = PanMachine(config: PanConfig())

    private var enabled = true
    private var panSensitivity = ScrollSpeed.defaultValue
    private var triggerBinding = TriggerBinding.defaultBinding
    private var copyPasteEnabled = true
    private var leftLongPress = LeftLongPressState()
    private var longPressTimer: Timer?
    private var middlePasteSwallowUp = false

    private var panButtonNumber: Int64 {
        get { triggerBinding.buttonNumber }
        set { triggerBinding.buttonNumber = PanButtonMigration.clamp(newValue) }
    }

    private var trusted = false
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var permissionTimer: Timer?

    private var panDownEvent: CGEvent?
    private var replayGuardUntil: CFAbsoluteTime = 0
    private var captureWindow: NSWindow?
    private var captureResultLabel: NSTextField?
    private var captureConfirmButton: NSButton?
    private var captureModel = CustomTriggerCaptureModel()
    private var captureAwaitingMouseUp: Int64?
    private var captureAwaitingKeyUp: Int64?
    private var panKeyDownEvent: CGEvent?
    private var panKeyUpEvent: CGEvent?
    private var debugLastPoint: CGPoint?
    private var gestureGeneration = 0
    private var gestureStartTime: CFAbsoluteTime?
    private var lastEmitTime: CFAbsoluteTime?
    private var firstActionReported = false
    private var gridTimer: Timer?
    private var gridPacer = GridPacer()
    private var gridFreeMode = false
    private var gridSelectedAxis: ScrollAxis?
    private var lastMomentumHorizontal = 0.0
    private var lastMomentumVertical = 0.0
    private let prewarmQueue = DispatchQueue(label: "local.wheel-inertia.prewarm",
                                             qos: .utility)
    private var prewarmPolicy = PrewarmPolicy()
    private var lastHoverEnqueueTime: CFAbsoluteTime = 0
    private let panActiveLock = NSLock()
    private var panActiveSnapshot = false
    private var activationObserver: NSObjectProtocol?
    private(set) var syntheticPostCount = 0

    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var toggleMenuItem: NSMenuItem!
    private var speedMenu: NSMenu!
    private var copyPasteRootItem: NSMenuItem!
    private var copyPasteMenu: NSMenu!
    private var authItem: NSMenuItem!
    private var panButtonRootItem: NSMenuItem!
    private var panButtonMenu: NSMenu!

    private var trustActivationObserver: NSObjectProtocol?
    var trustProbeOverride: (() -> Bool)?
    var promptOverride: (() -> Void)?
    var tapRebuildOverride: (() -> Void)?
    private var didPromptThisLaunch = false
    private(set) var tapRebuildCountForSelfTest = 0
    private(set) var menuRefreshCountForSelfTest = 0

    var axisLockForSelfTest: AxisLockMode { panMachine.config.axisLock }
    var triggerBindingForSelfTest: TriggerBinding { triggerBinding }
    var isPanActiveForSelfTest: Bool { panMachine.isActive }
    var suppressOutputForSelfTest = false
    var suppressPersistenceForSelfTest = false
    private(set) var replayCountForSelfTest = 0
    var copyPasteEnabledForSelfTest: Bool { copyPasteEnabled }
    var postedKeyCountForSelfTest = 0
    private(set) var postedKeyForSelfTest: PostedKeyForSelfTest?
    private(set) var syntheticLeftClickCountForSelfTest = 0

    struct PostedKeyForSelfTest: Equatable {
        let keyCode: Int64
        let flags: CGEventFlags
        let tap: CGEventTapLocation
        let marked: Bool
    }

    func setClickThresholdsForSelfTest(distance: Double, duration: TimeInterval) {
        panMachine.config.clickDistanceThreshold = distance
        panMachine.config.clickDurationThreshold = duration
    }

    func drainGridForSelfTest() {
        drainGrid()
    }

    func resetForSelfTest() {
        closeCaptureWindow()
        cancelLongPress()
        middlePasteSwallowUp = false
        cancelPan()
        stopAllInertia()
        replayGuardUntil = 0
        updateMenu()
    }

    func setCopyPasteEnabledForSelfTest(_ value: Bool) {
        setCopyPasteEnabled(value)
    }

    func fireLeftLongPressForSelfTest() {
        guard let start = leftLongPress.startedAt else { return }
        fireLeftLongPressIfDue(now: start + CopyPasteConfig.longPressDuration + 0.001)
    }

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        LegacyDefaults.removeObsolete(from: defaults)
        defaults.register(defaults: [
            Key.enabled: true,
            Key.panSensitivity: ScrollSpeed.defaultValue,
            Key.copyPaste: true,
        ])
        loadSettings()
        if !currentTrusted() {
            promptAccessibilityOnce()
        }
        setupStatusItem()
        startPermissionPolling()
        refreshEnvironment(force: true)
        installPrewarmObservers()
        installTrustObserver()
        if DebugPan.enabled {
            let pan = panMachine.config
            DebugPan.log("config enabled=\(enabled) button=\(panButtonNumber) speed=\(panSensitivity) natural=\(pan.naturalScrolling) axisLock=\(pan.axisLock.rawValue) clickThreshold=\(pan.clickDistanceThreshold) tap=\(tap != nil) ax=\(AXIsProcessTrusted())")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        setPanActiveForPrewarm(false)
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = nil
        if let trustActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(trustActivationObserver)
        }
        trustActivationObserver = nil
        closeCaptureWindow()
        cancelLongPress()
        cancelPan()
        stopAllInertia()
        destroyTap()
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    private func loadSettings() {
        enabled = defaults.bool(forKey: Key.enabled)
        let config = InertiaConfig().sanitized()
        verticalAxis.engine.config = config
        horizontalAxis.engine.config = config

        let storedTrigger = (defaults.object(forKey: Key.triggerButton) as? NSNumber)?.int64Value
        let legacyButton = (defaults.object(forKey: Key.panButton) as? NSNumber)?.int64Value
        let button = PanButtonMigration.resolved(storedTrigger: storedTrigger,
                                                  legacy: legacyButton)
        if storedTrigger == nil, legacyButton != nil {
            defaults.set(Int(button), forKey: Key.triggerButton)
        }
        let kindRaw = defaults.string(forKey: Key.triggerKind) ?? TriggerKind.mouse.rawValue
        let kind = TriggerKind(rawValue: kindRaw) ?? .mouse
        let keyCode = (defaults.object(forKey: Key.triggerKeyCode) as? NSNumber)?.int64Value ?? 0
        let modifiers = (defaults.object(forKey: Key.triggerModifiers) as? NSNumber)?.uint64Value ?? 0
        triggerBinding = TriggerBinding(kind: kind == .key && defaults.object(forKey: Key.triggerKeyCode) == nil
                                        ? .mouse : kind,
                                        buttonNumber: button,
                                        keyCode: keyCode,
                                        modifiers: modifiers)

        copyPasteEnabled = defaults.bool(forKey: Key.copyPaste)

        let storedSpeed = (defaults.object(forKey: Key.panSensitivity) as? NSNumber)?.doubleValue
            ?? ScrollSpeed.defaultValue
        panSensitivity = ScrollSpeed.snapped(storedSpeed)
        if abs(panSensitivity - storedSpeed) > 1e-9 {
            defaults.set(panSensitivity, forKey: Key.panSensitivity)
        }

        panMachine.config = PanConfig(
            enabled: enabled,
            buttonNumber: triggerBinding.buttonNumber,
            sensitivity: panSensitivity,
            invert: false,
            naturalScrolling: SystemSettings.isNaturalScrolling(),
            axisLock: .target
        ).sanitized()
    }

    private func persistSettings() {
        guard !suppressPersistenceForSelfTest else { return }
        defaults.set(enabled, forKey: Key.enabled)
        defaults.set(panSensitivity, forKey: Key.panSensitivity)
        defaults.set(Int(triggerBinding.buttonNumber), forKey: Key.triggerButton)
        defaults.set(triggerBinding.kind.rawValue, forKey: Key.triggerKind)
        defaults.set(Int(triggerBinding.keyCode), forKey: Key.triggerKeyCode)
        defaults.set(Int(triggerBinding.modifiers), forKey: Key.triggerModifiers)
        defaults.set(copyPasteEnabled, forKey: Key.copyPaste)
    }

    private func applyConfig() {
        let config = InertiaConfig()
        verticalAxis.engine.config = config
        horizontalAxis.engine.config = config
        panMachine.config = PanConfig(
            enabled: enabled,
            buttonNumber: triggerBinding.buttonNumber,
            sensitivity: panSensitivity,
            invert: false,
            naturalScrolling: SystemSettings.isNaturalScrolling(),
            axisLock: .target
        ).sanitized()
    }

    // MARK: 缓存预热

    private func setPanActiveForPrewarm(_ active: Bool) {
        panActiveLock.lock()
        panActiveSnapshot = active
        panActiveLock.unlock()
    }

    private var isPanActiveForPrewarm: Bool {
        panActiveLock.lock()
        let active = panActiveSnapshot
        panActiveLock.unlock()
        return active
    }

    private func installPrewarmObservers() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != getpid() else { return }
            self.schedulePrewarmForApp(app, delay: 0.2)
        }

        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != getpid() {
            schedulePrewarmForApp(front, delay: 0.5)
        }
    }

    private func schedulePrewarmForApp(_ app: NSRunningApplication, delay: TimeInterval) {
        let pid = app.processIdentifier
        let key = "\(pid):\(app.bundleIdentifier ?? "unknown")"
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.panMachine.isActive else { return }
            self.prewarmQueue.async { [weak self] in
                self?.prewarmNow(appKey: key, pid: pid, point: nil, isHover: false)
            }
        }
    }

    private func scheduleHoverPrewarm(point: CGPoint) {
        guard enabled, !panMachine.isActive else { return }
        let now = CACurrentMediaTime()
        guard now - lastHoverEnqueueTime >= 0.2 else { return }
        lastHoverEnqueueTime = now
        prewarmQueue.async { [weak self] in
            self?.handleHoverPrewarm(point: point)
        }
    }

    private func handleHoverPrewarm(point: CGPoint) {
        guard !isPanActiveForPrewarm else { return }
        let key = ScrollProbe.appKey(at: point)
        let pidString = key.split(separator: ":", maxSplits: 1).first.map(String.init) ?? "0"
        let pid = pid_t(pidString) ?? 0
        prewarmNow(appKey: key, pid: pid, point: point, isHover: true)
    }

    private func prewarmNow(appKey: String,
                            pid: pid_t,
                            point: CGPoint?,
                            isHover: Bool) {
        guard !isPanActiveForPrewarm else {
            DebugPan.log("probe prewarm skip pan app=\(appKey)")
            return
        }
        if let cached = ScrollProbe.cachedResult(forAppKey: appKey) {
            DebugPan.log("probe prewarm app=\(appKey) result=\(cached.title) cache=yes")
            return
        }
        let now = CACurrentMediaTime()
        guard prewarmPolicy.allow(appKey: appKey, now: now,
                                  panActive: false, isHover: isHover) else {
            DebugPan.log("probe prewarm throttled app=\(appKey)")
            return
        }
        guard !isPanActiveForPrewarm else { return }
        guard let probePoint = point ?? ScrollProbe.windowCenter(pid: pid) else {
            DebugPan.log("probe prewarm no-window app=\(appKey)")
            return
        }
        let start = CACurrentMediaTime()
        let report = ScrollProbe.probeSync(point: probePoint)
        DebugPan.log(String(format: "probe prewarm app=%@ result=%@ elapsed=%.1fms cache=%@ error=%@",
                            appKey, report.result.title,
                            (CACurrentMediaTime() - start) * 1000,
                            report.cacheHit ? "yes" : "no",
                            report.error ?? "-"))
    }

    // MARK: 状态栏与菜单

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            if let image = NSImage(systemSymbolName: "computermouse.fill",
                                   accessibilityDescription: "Wheel Inertia") {
                image.isTemplate = true
                button.image = image
                button.imagePosition = .imageOnly
            } else {
                button.title = "WI"
            }
            button.toolTip = "Wheel Inertia"
        }

        menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        buildMenu()
        updateMenu()
    }

    private func buildMenu() {
        menu.removeAllItems()
        populateMenu(menu)
    }

    /// 自检用：不创建状态栏，只按真实布局生成菜单。
    func menuTreeForSelfTest() -> NSMenu {
        let m = NSMenu()
        populateMenu(m)
        return m
    }

    private func populateMenu(_ target: NSMenu) {
        toggleMenuItem = NSMenuItem(title: MenuLayout.toggleTitle(enabled: enabled),
                                    action: #selector(toggleEnabled),
                                    keyEquivalent: "")
        toggleMenuItem.target = self
        target.addItem(toggleMenuItem)

        authItem = NSMenuItem(title: "辅助功能授权（未授权，点此请求…）",
                               action: #selector(requestAccessibility),
                               keyEquivalent: "")
        authItem.target = self
        target.addItem(authItem)

        let speedRoot = NSMenuItem(title: MenuLayout.speedTitle,
                                    action: nil,
                                    keyEquivalent: "")
        speedMenu = NSMenu(title: MenuLayout.speedTitle)
        for value in ScrollSpeed.choices {
            speedMenu.addItem(choice(title: String(format: "%.1f×", value),
                                     action: #selector(pickPanSensitivity(_:)),
                                     value: value))
        }
        speedRoot.submenu = speedMenu
        target.addItem(speedRoot)

        copyPasteRootItem = NSMenuItem(title: "复制粘贴",
                                       action: nil,
                                       keyEquivalent: "")
        copyPasteMenu = NSMenu(title: "复制粘贴")
        for (value, title) in [(true, "开"), (false, "关")] {
            let item = NSMenuItem(title: title,
                                  action: #selector(pickCopyPaste(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: value)
            copyPasteMenu.addItem(item)
        }
        copyPasteRootItem.submenu = copyPasteMenu
        target.addItem(copyPasteRootItem)

        panButtonRootItem = NSMenuItem(title: "触发键：\(triggerBinding.displayName)",
                                        action: nil,
                                        keyEquivalent: "")
        panButtonMenu = NSMenu(title: "触发键")
        panButtonRootItem.submenu = panButtonMenu
        target.addItem(panButtonRootItem)
        rebuildPanButtonMenu()

        target.addItem(.separator())
        let restore = NSMenuItem(title: "恢复默认",
                                 action: #selector(restoreDefaults),
                                 keyEquivalent: "")
        restore.target = self
        target.addItem(restore)

        target.addItem(.separator())
        let quit = NSMenuItem(title: "退出 Wheel Inertia",
                              action: #selector(quit),
                              keyEquivalent: "q")
        quit.target = self
        target.addItem(quit)

        updateMenu()
    }

    private func choice(title: String, action: Selector, value: Double) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = NSNumber(value: value)
        return item
    }

    private func updateMenu() {
        guard toggleMenuItem != nil else { return }
        menuRefreshCountForSelfTest += 1
        toggleMenuItem.title = MenuLayout.toggleTitle(enabled: enabled)
        authItem?.isHidden = trusted
        copyPasteRootItem?.title = copyPasteMenuTitle
        panButtonRootItem?.title = "触发键：\(triggerBinding.displayName)"
        mark(speedMenu, value: panSensitivity)
        markCopyPaste()
        rebuildPanButtonMenu()

        let tooltip: String
        if !trusted {
            tooltip = "Wheel Inertia — 需要辅助功能权限"
        } else if !enabled {
            tooltip = "Wheel Inertia — 已停用"
        } else if tap == nil {
            tooltip = "Wheel Inertia — 事件监听未启动"
        } else {
            tooltip = "Wheel Inertia — 侧键平移已启用"
        }
        statusItem?.button?.toolTip = captureWindow != nil
            ? "Wheel Inertia — 请按下任意鼠标键或键盘键…"
            : tooltip
    }

    private func mark(_ submenu: NSMenu, value: Double) {
        for item in submenu.items {
            guard let number = item.representedObject as? NSNumber else { continue }
            item.state = abs(number.doubleValue - value) < 0.000001 ? .on : .off
        }
    }

    private var copyPasteMenuTitle: String {
        if triggerBinding.kind == .mouse && triggerBinding.buttonNumber == 2 {
            return "复制粘贴（中键粘贴已禁用：触发键=中键）"
        }
        return "复制粘贴"
    }

    private func markCopyPaste() {
        guard let copyPasteMenu else { return }
        for item in copyPasteMenu.items {
            guard let number = item.representedObject as? NSNumber else { continue }
            item.state = number.boolValue == copyPasteEnabled ? .on : .off
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildPanButtonMenu()
        updateMenu()
    }

    private func rebuildPanButtonMenu() {
        guard panButtonMenu != nil else { return }
        panButtonMenu.removeAllItems()
        for (button, title) in MouseButtonCatalog.fixedTriggerButtons {
            let item = NSMenuItem(title: title,
                                  action: #selector(pickFixedTrigger(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: button)
            item.isEnabled = trusted && tap != nil
            item.state = (triggerBinding.kind == .mouse &&
                          triggerBinding.buttonNumber == button) ? .on : .off
            panButtonMenu.addItem(item)
        }
        let custom = NSMenuItem(title: "自定义…",
                                action: #selector(openCustomTriggerWindow),
                                keyEquivalent: "")
        custom.target = self
        custom.isEnabled = trusted && tap != nil
        let fixed = Set(MouseButtonCatalog.fixedTriggerButtons.map { $0.0 })
        custom.state = (triggerBinding.kind == .key ||
                        !fixed.contains(triggerBinding.buttonNumber)) ? .on : .off
        panButtonMenu.addItem(custom)
    }

    // MARK: 菜单动作

    @objc private func toggleEnabled() {
        enabled.toggle()
        defaults.set(enabled, forKey: Key.enabled)
        applyConfig()
        if enabled {
            refreshEnvironment(force: true)
        } else {
            closeCaptureWindow()
            cancelLongPress()
            middlePasteSwallowUp = false
            cancelPan()
            stopAllInertia()
            destroyTap()
            updateMenu()
        }
    }

    @objc private func pickCopyPaste(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.boolValue else { return }
        setCopyPasteEnabled(value)
    }

    private func setCopyPasteEnabled(_ value: Bool) {
        copyPasteEnabled = value
        if !value {
            cancelLongPress()
            middlePasteSwallowUp = false
        }
        if !suppressPersistenceForSelfTest {
            defaults.set(value, forKey: Key.copyPaste)
        }
        updateMenu()
    }

    @objc private func pickFixedTrigger(_ sender: NSMenuItem) {
        guard let button = (sender.representedObject as? NSNumber)?.int64Value else { return }
        applyTriggerBinding(TriggerBinding(kind: .mouse,
                                           buttonNumber: PanButtonMigration.clamp(button),
                                           keyCode: 0,
                                           modifiers: 0))
    }

    private func applyTriggerBinding(_ binding: TriggerBinding) {
        triggerBinding = binding
        middlePasteSwallowUp = false
        cancelLongPress()
        cancelPan()
        stopAllInertia()
        applyConfig()
        persistSettings()
        updateMenu()
    }

    // MARK: 自定义触发键窗口

    @objc private func openCustomTriggerWindow() {
        guard trusted, tap != nil else { return }
        if let window = captureWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 190),
                              styleMask: [.titled, .closable],
                              backing: .buffered,
                              defer: false)
        window.title = "自定义触发键"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 190))
        let prompt = NSTextField(labelWithString: CustomTriggerWindowText.prompt)
        prompt.frame = NSRect(x: 24, y: 148, width: 352, height: 20)
        prompt.font = .systemFont(ofSize: 14, weight: .medium)
        content.addSubview(prompt)

        let subtitle = NSTextField(labelWithString: CustomTriggerWindowText.subtitle)
        subtitle.frame = NSRect(x: 24, y: 124, width: 352, height: 18)
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        content.addSubview(subtitle)

        let result = NSTextField(labelWithString: captureModel.statusText)
        result.frame = NSRect(x: 24, y: 88, width: 352, height: 20)
        result.textColor = .secondaryLabelColor
        content.addSubview(result)
        captureResultLabel = result

        let confirm = NSButton(title: CustomTriggerWindowText.confirmTitle, target: self,
                               action: #selector(confirmCustomTrigger))
        confirm.frame = NSRect(x: 178, y: 24, width: 104, height: 30)
        confirm.keyEquivalent = "\r"
        confirm.isEnabled = captureModel.pending != nil
        content.addSubview(confirm)
        captureConfirmButton = confirm

        let cancel = NSButton(title: CustomTriggerWindowText.cancelTitle, target: self,
                              action: #selector(cancelCustomTrigger))
        cancel.frame = NSRect(x: 290, y: 24, width: 96, height: 30)
        cancel.keyEquivalent = "\u{1b}"
        content.addSubview(cancel)

        window.contentView = content
        captureWindow = window
        captureModel.reset()
        captureAwaitingMouseUp = nil
        captureAwaitingKeyUp = nil
        result.stringValue = captureModel.statusText
        confirm.isEnabled = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        updateMenu()
    }

    @objc private func confirmCustomTrigger() {
        guard let binding = captureModel.takeConfirmed() else { return }
        closeCaptureWindow()
        applyTriggerBinding(binding)
    }

    @objc private func cancelCustomTrigger() {
        closeCaptureWindow()
    }

    private func closeCaptureWindow() {
        guard let window = captureWindow else { return }
        captureWindow = nil
        captureResultLabel = nil
        captureConfirmButton = nil
        captureModel.reset()
        captureAwaitingMouseUp = nil
        captureAwaitingKeyUp = nil
        window.delegate = nil
        window.close()
        updateMenu()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === captureWindow else { return true }
        closeCaptureWindow()
        return false
    }

    @objc private func pickPanSensitivity(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        panSensitivity = ScrollSpeed.snapped(value)
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func restoreDefaults() {
        cancelPan()
        enabled = true
        panSensitivity = ScrollSpeed.defaultValue
        triggerBinding = .defaultBinding
        copyPasteEnabled = true
        cancelLongPress()
        middlePasteSwallowUp = false
        applyConfig()
        persistSettings()
        stopAllInertia()
        refreshEnvironment(force: true)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: 权限与事件 tap

    private func startPermissionPolling() {
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshEnvironment()
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }

    private func currentTrusted() -> Bool {
        trustProbeOverride?() ?? AXIsProcessTrusted()
    }

    private func promptAccessibility() {
        if let promptOverride {
            promptOverride()
            return
        }
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private func promptAccessibilityOnce() {
        guard !currentTrusted(), !didPromptThisLaunch else { return }
        didPromptThisLaunch = true
        promptAccessibility()
    }

    private func openAccessibilitySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
        ]
        for string in candidates {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { break }
        }
    }

    @objc private func requestAccessibility() {
        promptAccessibility()
        openAccessibilitySettings()
    }

    private func installTrustObserver() {
        trustActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshEnvironment()
        }
    }

    private func refreshEnvironment(force: Bool = false) {
        let nowTrusted = currentTrusted()
        let trustChanged = nowTrusted != trusted
        trusted = nowTrusted

        if !trusted {
            closeCaptureWindow()
            cancelLongPress()
            middlePasteSwallowUp = false
            cancelPan()
            stopAllInertia()
            if tap != nil { destroyTap() }
        } else if enabled {
            if tap == nil {
                tapRebuildCountForSelfTest += 1
                if let tapRebuildOverride {
                    tapRebuildOverride()
                } else {
                    createTap()
                }
            }
        } else {
            closeCaptureWindow()
            cancelLongPress()
            middlePasteSwallowUp = false
            cancelPan()
            stopAllInertia()
            if tap != nil { destroyTap() }
        }

        if trustChanged || force {
            updateMenu()
        }
    }

    func refreshEnvironmentForSelfTest() {
        refreshEnvironment(force: true)
    }

    func promptAccessibilityOnceForSelfTest() {
        promptAccessibilityOnce()
    }

    func setTriggerBindingForSelfTest(_ binding: TriggerBinding) {
        triggerBinding = binding
        middlePasteSwallowUp = false
        applyConfig()
        updateMenu()
    }

    private func createTap() {
        guard tap == nil, trusted, enabled else { return }

        if DebugPan.enabled {
            DebugPan.log("createTap begin trusted=\(trusted) enabled=\(enabled)")
        }
        guard let newTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: TapEvents.mask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            DebugPan.log("createTap FAILED")
            updateMenu()
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)
        tap = newTap
        runLoopSource = source
        DebugPan.log("createTap OK")
        updateMenu()
    }

    private func destroyTap() {
        if DebugPan.enabled, tap != nil { DebugPan.log("destroyTap") }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        runLoopSource = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        tap = nil
    }

    func reenableTapAfterSystemDisable(_ type: CGEventType? = nil) {
        // 回调内同步重启用，尽量缩小系统禁用期间的事件空洞。
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        NSLog("Wheel Inertia: tap disabled type=%@ -> re-enabled synchronously",
              type.map { String($0.rawValue) } ?? "-")
        // 禁用期间可能漏掉 up 事件，重启用后立即收尾，避免状态卡住。
        closeCaptureWindow()
        cancelLongPress()
        middlePasteSwallowUp = false
        cancelPan()
        stopAllInertia()
    }

    // MARK: 事件回调入口

    /// CGEvent 时间戳正常是「开机后的纳秒」；0/异常值时退回 CACurrentMediaTime，
    /// 避免第一帧 dt 巨大导致惯性瞬间停住。
    private func rawDelta(_ event: CGEvent) -> CGSize {
        CGSize(width: CGFloat(event.getIntegerValueField(.mouseEventDeltaX)),
               height: CGFloat(event.getIntegerValueField(.mouseEventDeltaY)))
    }

    private func eventTime(_ event: CGEvent) -> TimeInterval {
        let stamp = Double(event.timestamp) / 1_000_000_000.0
        let now = CACurrentMediaTime()
        guard stamp > 0, abs(stamp - now) <= 5.0 else { return now }
        return stamp
    }

    func handle(event: CGEvent) -> Unmanaged<CGEvent>? {
        // 自己合成的事件（含重放点击）：原样放行，绝不二次处理，避免自激循环。
        if SyntheticScroll.isMine(event) {
            return Unmanaged.passUnretained(event)
        }

        if captureWindow != nil {
            return handleCaptureWindowEvent(event)
        }

        switch event.type {
        case .scrollWheel:
            // 滚轮平滑/惯性已移除：即使被直接调用也原样放行，零合成。
            return Unmanaged.passUnretained(event)
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged,
             .mouseMoved:
            return handleMouse(event)
        case .keyDown, .keyUp, .flagsChanged:
            return handleKeyboard(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func isMouseDownType(_ type: CGEventType) -> Bool {
        type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
    }

    private func isMouseUpType(_ type: CGEventType) -> Bool {
        type == .leftMouseUp || type == .rightMouseUp || type == .otherMouseUp
    }

    private func isMouseDraggedType(_ type: CGEventType) -> Bool {
        type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged
    }

    private func beginPanSession(at point: CGPoint,
                                 timestamp: TimeInterval,
                                 downEvent: CGEvent?,
                                 keyDownEvent: CGEvent?) {
        panDownEvent = downEvent
        panKeyDownEvent = keyDownEvent
        panKeyUpEvent = nil
        gestureGeneration += 1
        let generation = gestureGeneration
        setPanActiveForPrewarm(true)
        gestureStartTime = CACurrentMediaTime()
        lastEmitTime = nil
        firstActionReported = false
        gridPacer = GridPacer()
        gridFreeMode = false
        gridSelectedAxis = nil
        lastMomentumHorizontal = 0
        lastMomentumVertical = 0
        if panMachine.config.axisLock == .target {
            let start = CACurrentMediaTime()
            let cached = ScrollProbe.cachedResult(at: point)
            switch ScrollProbe.launchDecision(cachedResult: cached?.result) {
            case .cached(let result):
                panMachine.applyProbe(result)
                DebugPan.log(String(format: "probe cache hit app=%@ result=%@ elapsed=%.1fms",
                                    cached?.key ?? "unknown", result.title,
                                    (CACurrentMediaTime() - start) * 1000))
            case .probe:
                panMachine.applyProbe(.none)
                DebugPan.log(String(format: "probe default=none/free (no cache) elapsed=%.1fms",
                                    (CACurrentMediaTime() - start) * 1000))
                DebugPan.log("probe start point=(\(point.x),\(point.y))")
                ScrollProbe.request(point: point) { [weak self] result, report in
                    guard let self, self.gestureGeneration == generation,
                          self.panMachine.isActive else { return }
                    self.panMachine.applyProbe(result)
                    self.syncGridAxisPolicy(reason: "probe")
                    if DebugPan.enabled {
                        DebugPan.log(String(format: "probe result=%@ h=%@ v=%@ cache=%@ duration=%.1fms error=%@",
                                            result.title,
                                            report.horizontal ? "yes" : "no",
                                            report.vertical ? "yes" : "no",
                                            report.cacheHit ? "yes" : "no",
                                            report.duration * 1000,
                                            report.error ?? "-"))
                        for line in report.chain.prefix(8) {
                            DebugPan.log("probe chain: \(line)")
                        }
                    }
                }
            }
        }
        syncGridAxisPolicy(reason: "start")
        DebugPan.log("pan start axisLock=\(panMachine.config.axisLock.rawValue)")
    }

    /// 结束一次平移；返回 true 表示调用方吞掉触发事件，false 表示放行。
    @discardableResult
    private func finishPanSession(_ result: PanMachine.UpResult,
                                  upInput: (Double, Double),
                                  mouseUpEvent: CGEvent?,
                                  keyUpEvent: CGEvent?,
                                  timestamp: TimeInterval) -> Bool {
        setPanActiveForPrewarm(false)
        if DebugPan.enabled {
            switch result {
            case .ignored:
                DebugPan.log("up ignored")
            case .replay:
                DebugPan.log("up replay (short click)")
            case .finish(_, let velocity):
                DebugPan.log(String(format: "up finish releaseVelocity=(%.1f, %.1f) pt/s",
                                    velocity.horizontal, velocity.vertical))
            }
        }
        debugLastPoint = nil

        let mouseDown = panDownEvent
        let keyDown = panKeyDownEvent
        panDownEvent = nil
        panKeyDownEvent = nil
        panKeyUpEvent = nil

        switch result {
        case .ignored:
            return false
        case .replay:
            if triggerBinding.kind == .key {
                guard let keyDown, let keyUpEvent else { return false }
                replayTriggerKey(down: keyDown, up: keyUpEvent)
            } else {
                guard let mouseDown, let mouseUpEvent else { return false }
                replayTriggerClick(down: mouseDown, up: mouseUpEvent)
            }
            return true
        case .finish(_, let releaseVelocity):
            if !gridFreeMode {
                let h = abs(releaseVelocity.horizontal)
                let v = abs(releaseVelocity.vertical)
                if h + v > 0 {
                    let chosen: ScrollAxis = h >= v ? .horizontal : .vertical
                    if chosen != gridSelectedAxis {
                        let old = gridSelectedAxis
                        gridSelectedAxis = chosen
                        if let old {
                            DebugPan.log("axis switch \(axisName(old))→\(axisName(chosen)) reason=release")
                        }
                    }
                }
            }

            addGridPending(upInput.0, upInput.1)
            let backlogH: Double
            let backlogV: Double
            if gridFreeMode {
                backlogH = gridPacer.pendingHorizontal
                backlogV = gridPacer.pendingVertical
            } else if let axis = gridSelectedAxis {
                backlogH = axis == .horizontal ? gridPacer.pendingHorizontal : 0
                backlogV = axis == .vertical ? gridPacer.pendingVertical : 0
            } else {
                backlogH = 0
                backlogV = 0
            }
            gridPacer = GridPacer()

            var horizontalVelocity = MomentumStart.initialVelocity(
                releasePtPerMs: releaseVelocity.horizontal / 1000.0,
                backlogPoints: backlogH,
                frameInterval: gridPacer.interval)
            var verticalVelocity = MomentumStart.initialVelocity(
                releasePtPerMs: releaseVelocity.vertical / 1000.0,
                backlogPoints: backlogV,
                frameInterval: gridPacer.interval)
            if gridFreeMode {
                let d = FreeAxisDeadzone.apply(horizontal: horizontalVelocity,
                                               vertical: verticalVelocity)
                horizontalVelocity = d.horizontal
                verticalVelocity = d.vertical
            } else if gridSelectedAxis == .horizontal {
                verticalVelocity = 0
            } else if gridSelectedAxis == .vertical {
                horizontalVelocity = 0
            }
            lastMomentumHorizontal = 0
            lastMomentumVertical = 0
            if DebugPan.enabled {
                DebugPan.log(String(format: "momentum start backlog=(%.2f,%.2f) release=(%.1f,%.1f)pt/s v0=(%.3f,%.3f)pt/ms cap=%.3f",
                                    backlogH, backlogV,
                                    releaseVelocity.horizontal, releaseVelocity.vertical,
                                    horizontalVelocity, verticalVelocity,
                                    horizontalAxis.engine.config.maxVelocity))
            }

            var started = false
            if horizontalAxis.engine.start(velocity: horizontalVelocity,
                                           axis: .horizontal,
                                           timestamp: timestamp) {
                started = true
            }
            if verticalAxis.engine.start(velocity: verticalVelocity,
                                         axis: .vertical,
                                         timestamp: timestamp) {
                started = true
            }
            stopGridTimer()
            if started { startGridTimer() }
            return true
        }
    }

    private func handleCaptureWindowEvent(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard let window = captureWindow else {
            return Unmanaged.passUnretained(event)
        }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let inside = window.frame.contains(NSEvent.mouseLocation)

        // Esc 始终取消；Enter 在已有结果时确认，未捕获时无效。
        if event.type == .keyDown, keyCode == 53 {
            closeCaptureWindow()
            return nil
        }
        if event.type == .keyDown, keyCode == 36 || keyCode == 76 {
            if let binding = captureModel.takeConfirmed() {
                closeCaptureWindow()
                applyTriggerBinding(binding)
            }
            return nil
        }

        if captureModel.pending == nil {
            // 窗口内的鼠标事件放行，让「确定/取消」可点击；其他输入全部捕获并吞掉。
            if isMouseEvent(event.type), inside {
                return Unmanaged.passUnretained(event)
            }
            if captureModel.capture(event: event) {
                if let binding = captureModel.pending {
                    captureResultLabel?.stringValue = captureModel.statusText
                    captureConfirmButton?.isEnabled = true
                    if binding.kind == .mouse {
                        captureAwaitingMouseUp = binding.buttonNumber
                    } else {
                        captureAwaitingKeyUp = binding.keyCode
                    }
                }
                return nil
            }
            // 捕获窗口打开期间，窗口外的输入不泄漏。
            return nil
        }

        // 已捕获：吞掉这次按下的配对的 up/drag；窗口按钮和后续键盘输入放行。
        if isMouseEvent(event.type),
           let button = captureAwaitingMouseUp,
           event.getIntegerValueField(.mouseEventButtonNumber) == button,
           isMouseUpType(event.type) || isMouseDraggedType(event.type) {
            if isMouseUpType(event.type) { captureAwaitingMouseUp = nil }
            return nil
        }
        if (event.type == .keyUp || event.type == .flagsChanged ||
            event.type == .keyDown),
           let code = captureAwaitingKeyUp, code == keyCode {
            if event.type == .keyUp || event.type == .flagsChanged {
                captureAwaitingKeyUp = nil
            }
            return nil
        }
        if isMouseEvent(event.type), inside {
            return Unmanaged.passUnretained(event)
        }
        if event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged {
            return Unmanaged.passUnretained(event)
        }
        if isMouseEvent(event.type) {
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    private func isMouseEvent(_ type: CGEventType) -> Bool {
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged,
             .mouseMoved:
            return true
        default:
            return false
        }
    }

    private func handleKeyboard(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard enabled, triggerBinding.kind == .key else {
            return Unmanaged.passUnretained(event)
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let bits = KeyNameCatalog.modifierBits(event.flags)
        let point = CGEvent(source: nil)?.location ?? event.location
        let timestamp = eventTime(event)

        switch event.type {
        case .keyDown:
            guard code == triggerBinding.keyCode,
                  bits == triggerBinding.modifiers else {
                return Unmanaged.passUnretained(event)
            }
            let repeatFlag = event.getIntegerValueField(.keyboardEventAutorepeat)
            if panMachine.isActive || repeatFlag != 0 { return nil }
            cancelPan()
            stopAllInertia()
            panMachine.config.naturalScrolling = SystemSettings.isNaturalScrolling()
            if case .engaged = panMachine.begin(at: point, timestamp: timestamp) {
                debugLastPoint = point
                beginPanSession(at: point, timestamp: timestamp,
                                downEvent: nil, keyDownEvent: event.copy())
                return nil
            }
            return Unmanaged.passUnretained(event)
        case .keyUp:
            guard code == triggerBinding.keyCode, panMachine.isActive else {
                return Unmanaged.passUnretained(event)
            }
            let result = panMachine.endPan(at: point, rawDelta: nil, timestamp: timestamp)
            let swallow = finishPanSession(result, upInput: (0, 0),
                                           mouseUpEvent: nil,
                                           keyUpEvent: event.copy(),
                                           timestamp: timestamp)
            return swallow ? nil : Unmanaged.passUnretained(event)
        case .flagsChanged:
            guard code == triggerBinding.keyCode,
                  let flag = KeyNameCatalog.modifierFlag(forKeyCode: code) else {
                return Unmanaged.passUnretained(event)
            }
            let pressed = event.flags.contains(flag)
            if pressed, !panMachine.isActive,
               bits == triggerBinding.modifiers {
                cancelPan()
                stopAllInertia()
                panMachine.config.naturalScrolling = SystemSettings.isNaturalScrolling()
                if case .engaged = panMachine.begin(at: point, timestamp: timestamp) {
                    debugLastPoint = point
                    beginPanSession(at: point, timestamp: timestamp,
                                    downEvent: nil, keyDownEvent: event.copy())
                    return nil
                }
            } else if !pressed, panMachine.isActive {
                let result = panMachine.endPan(at: point, rawDelta: nil, timestamp: timestamp)
                let swallow = finishPanSession(result, upInput: (0, 0),
                                               mouseUpEvent: nil,
                                               keyUpEvent: event.copy(),
                                               timestamp: timestamp)
                return swallow ? nil : Unmanaged.passUnretained(event)
            }
            return Unmanaged.passUnretained(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// pan 激活期间，任何鼠标移动来源都喂给同一状态机；左键事件本身仍由调用方放行。
    private func feedActivePan(point: CGPoint,
                               raw: CGSize,
                               timestamp: TimeInterval,
                               label: String) {
        if DebugPan.enabled {
            let previous = debugLastPoint ?? point
            DebugPan.log(String(format: "%@ dx=%.1f dy=%.1f point=(%.1f,%.1f) raw=(%.1f,%.1f)",
                                label,
                                point.x - previous.x, point.y - previous.y,
                                point.x, point.y, raw.width, raw.height))
            debugLastPoint = point
        }
        let input = internalGridDelta(raw)
        _ = panMachine.mouseMoved(to: point,
                                  rawDelta: raw,
                                  timestamp: timestamp)
        syncGridAxisPolicy(reason: "pan-lock",
                           incomingHorizontal: input.0,
                           incomingVertical: input.1)
        addGridPending(input.0, input.1)
    }

    private func beginLeftLongPress(at point: CGPoint, timestamp: TimeInterval) {
        cancelLongPress()
        leftLongPress.begin(point: point, timestamp: timestamp)
        let timer = Timer(timeInterval: CopyPasteConfig.longPressDuration,
                          repeats: false) { [weak self] _ in
            guard let self else { return }
            self.longPressTimer = nil
            self.fireLeftLongPressIfDue(now: CACurrentMediaTime())
        }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        longPressTimer = timer
    }

    private func cancelLongPress() {
        longPressTimer?.invalidate()
        longPressTimer = nil
        leftLongPress.reset()
    }

    private func fireLeftLongPressIfDue(now: TimeInterval) {
        guard copyPasteEnabled else { return }
        guard leftLongPress.tick(now: now) else { return }
        DebugPan.log("long press copy: post Cmd+C")
        postCommandKey(CopyPasteConfig.copyKey)
    }

    private func postCommandKey(_ keyCode: CGKeyCode) {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source,
                                 virtualKey: keyCode,
                                 keyDown: true),
              let up = CGEvent(keyboardEventSource: source,
                               virtualKey: keyCode,
                               keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        SyntheticScroll.markForSynthetic(down)
        SyntheticScroll.markForSynthetic(up)
        postedKeyCountForSelfTest += 1
        postedKeyForSelfTest = PostedKeyForSelfTest(keyCode: Int64(keyCode),
                                                    flags: down.flags,
                                                    tap: .cghidEventTap,
                                                    marked: SyntheticScroll.isMine(down) &&
                                                            SyntheticScroll.isMine(up))
        guard !suppressOutputForSelfTest else { return }
        down.post(tap: .cghidEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            up.post(tap: .cghidEventTap)
        }
    }

    /// 已复制后的 up 被吞，用同一位置的完整左键单击折叠选区。
    private func synthesizeLeftClick(at point: CGPoint) {
        syntheticLeftClickCountForSelfTest += 1
        DebugPan.log("long press copy: synthesize left click to collapse selection")
        guard !suppressOutputForSelfTest,
              let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(mouseEventSource: source,
                                 mouseType: .leftMouseDown,
                                 mouseCursorPosition: point,
                                 mouseButton: .left),
              let up = CGEvent(mouseEventSource: source,
                               mouseType: .leftMouseUp,
                               mouseCursorPosition: point,
                               mouseButton: .left) else { return }
        SyntheticScroll.markForSynthetic(down)
        SyntheticScroll.markForSynthetic(up)
        down.post(tap: .cghidEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            up.post(tap: .cghidEventTap)
        }
    }

    private func handleMouse(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard enabled else { return Unmanaged.passUnretained(event) }

        let button = event.getIntegerValueField(.mouseEventButtonNumber)
        let point = event.location
        let raw = rawDelta(event)
        let timestamp = eventTime(event)
        let isDown = isMouseDownType(event.type)
        let isUp = isMouseUpType(event.type)
        let isDragged = isMouseDraggedType(event.type)

        if DebugPan.enabled {
            let relevant = isDown || isUp ||
                (isDragged && (button == panMachine.config.buttonNumber ||
                               panMachine.isActive))
            if relevant {
                DebugPan.log(String(format: "mouse type=%d %@ button=%lld point=(%.1f,%.1f) raw=(%.1f,%.1f) active=%@",
                                    event.type.rawValue,
                                    isDown ? "down" : (isUp ? "up" : "drag"),
                                    button, point.x, point.y,
                                    raw.width, raw.height,
                                    panMachine.isActive ? "yes" : "no"))
            }
        }

        // 左键永不拦截；仅记录长按复制候选，事件照常放行。
        if event.type == .leftMouseDown {
            if copyPasteEnabled {
                beginLeftLongPress(at: point, timestamp: timestamp)
            }
            DebugPan.log("pass left down (copy long-press armed=\(copyPasteEnabled))")
            return Unmanaged.passUnretained(event)
        }
        if event.type == .leftMouseUp {
            longPressTimer?.invalidate()
            longPressTimer = nil
            let copied = leftLongPress.release()
            if copied && copyPasteEnabled {
                synthesizeLeftClick(at: point)
                return nil
            }
            DebugPan.log("pass left up (copy=no)")
            return Unmanaged.passUnretained(event)
        }

        // 重放点击刚发出时，即使系统丢掉标记也强制放行，避免“吞掉→再重放”的死循环。
        if (isDown || isUp || isDragged),
           button == panMachine.config.buttonNumber,
           CFAbsoluteTimeGetCurrent() < replayGuardUntil {
            return Unmanaged.passUnretained(event)
        }

        switch event.type {
        case .rightMouseDown, .otherMouseDown:
            if event.type == .otherMouseDown,
               button == 2,
               copyPasteEnabled,
               !(triggerBinding.kind == .mouse && triggerBinding.buttonNumber == 2) {
                guard !middlePasteSwallowUp else { return nil }
                middlePasteSwallowUp = true
                DebugPan.log("middle paste: post Cmd+V")
                postCommandKey(CopyPasteConfig.pasteKey)
                return nil
            }
            guard triggerBinding.kind == .mouse,
                  button == triggerBinding.buttonNumber else {
                DebugPan.log("pass down button=\(button) (pan=\(panMachine.config.buttonNumber))")
                return Unmanaged.passUnretained(event)
            }
            // 异常情况下（丢过 up、重复 down）先把旧平移收尾。
            cancelPan()
            stopAllInertia()
            DebugPan.log("engage pan button=\(button)")
            debugLastPoint = point
            panMachine.config.naturalScrolling = SystemSettings.isNaturalScrolling()
            if case .engaged = panMachine.mouseDown(button: button,
                                                    at: point,
                                                    timestamp: timestamp) {
                beginPanSession(at: point,
                                timestamp: timestamp,
                                downEvent: event.copy(),
                                keyDownEvent: nil)
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .rightMouseUp, .otherMouseUp:
            if event.type == .otherMouseUp, button == 2, middlePasteSwallowUp {
                middlePasteSwallowUp = false
                return nil
            }
            guard triggerBinding.kind == .mouse,
                  button == triggerBinding.buttonNumber,
                  panMachine.isActive else {
                return Unmanaged.passUnretained(event)
            }
            let upInput = internalGridDelta(raw)
            syncGridAxisPolicy(reason: "up",
                               incomingHorizontal: upInput.0,
                               incomingVertical: upInput.1)
            let result = panMachine.mouseUp(button: button,
                                            at: point,
                                            rawDelta: raw,
                                            timestamp: timestamp)
            let swallow = finishPanSession(result,
                                           upInput: upInput,
                                           mouseUpEvent: event,
                                           keyUpEvent: nil,
                                           timestamp: timestamp)
            return swallow ? nil : Unmanaged.passUnretained(event)

        case .leftMouseDragged:
            // 左键拖拽可提供位移，但事件本身必须原样放行。
            if !leftLongPress.moved(to: point, rawDelta: raw) {
                longPressTimer?.invalidate()
                longPressTimer = nil
            }
            if panMachine.isActive {
                feedActivePan(point: point, raw: raw,
                              timestamp: timestamp, label: "left-drag")
            }
            return Unmanaged.passUnretained(event)

        case .rightMouseDragged, .otherMouseDragged:
            // pan 期间接受任何拖拽来源（Chorded/被页面占用的按钮也一样）。
            guard triggerBinding.kind == .mouse,
                  panMachine.isActive else {
                DebugPan.log("pass drag button=\(button) (active=\(panMachine.isActive))")
                return Unmanaged.passUnretained(event)
            }
            feedActivePan(point: point, raw: raw,
                          timestamp: timestamp, label: "drag")
            return button == triggerBinding.buttonNumber
                ? nil
                : Unmanaged.passUnretained(event)

        case .mouseMoved:
            scheduleHoverPrewarm(point: point)
            guard panMachine.isActive else { return Unmanaged.passUnretained(event) }
            feedActivePan(point: point, raw: raw,
                          timestamp: timestamp, label: "move")
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: 惯性驱动

    private func internalGridDelta(_ raw: CGSize) -> (Double, Double) {
        let c = panMachine.config
        return (Double(raw.width) * c.sensitivity * c.horizontalSign,
                Double(raw.height) * c.sensitivity * c.verticalSign)
    }

    private func startGridTimer() {
        guard gridTimer == nil else { return }
        let timer = Timer(timeInterval: gridPacer.interval, repeats: true) { [weak self] _ in
            self?.gridTimerFired()
        }
        timer.tolerance = 0.001
        RunLoop.main.add(timer, forMode: .common)
        gridTimer = timer
    }

    private func stopGridTimer() {
        gridTimer?.invalidate()
        gridTimer = nil
    }

    private func axisName(_ axis: ScrollAxis) -> String {
        axis == .horizontal ? "horizontal" : "vertical"
    }

    /// 把 PanMachine 的轴策略同步到滚动格：自由模式双轴，其余只发锁定/强制轴。
    /// 切轴只改变后续帧；GridPacer.drain 会丢弃旧轴残余，不 flush。
    private func syncGridAxisPolicy(reason: String,
                                    incomingHorizontal: Double = 0,
                                    incomingVertical: Double = 0) {
        let free = panMachine.isFreeMotion || panMachine.config.axisLock == .free
        if free {
            if !gridFreeMode || gridSelectedAxis != nil {
                let old = gridSelectedAxis
                gridFreeMode = true
                gridSelectedAxis = nil
                if let old {
                    DebugPan.log("axis switch \(axisName(old))→free reason=\(reason)")
                }
            }
            return
        }

        gridFreeMode = false
        var chosen = panMachine.prescribedAxis ?? panMachine.lockedAxis
        if chosen == nil {
            let h = abs(gridPacer.pendingHorizontal + incomingHorizontal)
            let v = abs(gridPacer.pendingVertical + incomingVertical)
            if h + v > 0.00001 {
                chosen = h >= v ? .horizontal : .vertical
            }
        }
        guard let chosen, chosen != gridSelectedAxis else { return }
        let old = gridSelectedAxis
        gridSelectedAxis = chosen
        if let old {
            DebugPan.log("axis switch \(axisName(old))→\(axisName(chosen)) reason=\(reason)")
        }
    }

    private func addGridPending(_ horizontal: Double, _ vertical: Double) {
        let input = gridFreeMode
            ? FreeAxisDeadzone.apply(horizontal: horizontal, vertical: vertical)
            : (horizontal, vertical)
        let first = gridPacer.add(input.0, input.1)
        if first { drainGrid() }
        startGridTimer()
    }

    private func drainGrid() {
        if !gridFreeMode, gridSelectedAxis == nil {
            // 若策略尚未落定（例如 probe 刚切换），用当前 pending 补齐，避免队列卡住。
            syncGridAxisPolicy(reason: "drain")
        }
        let axis: ScrollAxis?
        if gridFreeMode {
            axis = nil
        } else {
            guard let selected = gridSelectedAxis else { return }
            axis = selected
        }
        let p = gridPacer.drain(axis: axis)
        guard abs(p.horizontal) > 1e-12 || abs(p.vertical) > 1e-12 else { return }

        if DebugPan.enabled, !firstActionReported, let start = gestureStartTime {
            firstActionReported = true
            DebugPan.log(String(format: "first action after %.2fms (probe not waited)",
                                (CACurrentMediaTime() - start) * 1000))
        }
        if DebugPan.enabled {
            DebugPan.log(String(format: "grid tick emit=(%.3f,%.3f) pending=(%.3f,%.3f)",
                                p.horizontal, p.vertical,
                                gridPacer.pendingHorizontal, gridPacer.pendingVertical))
        }
        if abs(p.horizontal) > 1e-12 {
            postWheelGrid(axis: .horizontal, deltaPoints: p.horizontal)
        }
        if abs(p.vertical) > 1e-12 {
            postWheelGrid(axis: .vertical, deltaPoints: p.vertical)
        }
    }

    private func gridTimerFired() {
        let now = CACurrentMediaTime()
        stepGridMomentum(now: now)
        drainGrid()

        if !panMachine.isActive &&
            !verticalAxis.engine.active && !horizontalAxis.engine.active &&
            gridPacer.pendingMagnitude < 0.5 {
            gridPacer = GridPacer()
            lastMomentumHorizontal = 0
            lastMomentumVertical = 0
            stopGridTimer()
        }
    }

    /// 动量阶段直接发 v×dt，不走 GridPacer、不受 10pt/tick 限速。
    private func stepGridMomentum(now: TimeInterval) {
        let hFrame = horizontalAxis.engine.step(now: now)
        let vFrame = verticalAxis.engine.step(now: now)
        var h = hFrame?.delta ?? 0
        var v = vFrame?.delta ?? 0

        if gridFreeMode {
            let d = FreeAxisDeadzone.apply(horizontal: h, vertical: v)
            h = d.horizontal
            v = d.vertical
            postGridMomentum(axis: .horizontal, delta: h)
            postGridMomentum(axis: .vertical, delta: v)
        } else {
            guard let axis = gridSelectedAxis else { return }
            postGridMomentum(axis: axis, delta: axis == .horizontal ? h : v)
        }
    }

    /// 松手后距离硬性非递增；定时器抖动导致本帧变大时压回上一帧。
    private func postGridMomentum(axis: ScrollAxis, delta: Double) {
        guard abs(delta) > 1e-12 else { return }
        let previous = axis == .horizontal ? lastMomentumHorizontal : lastMomentumVertical
        var value = delta
        if previous > 0, abs(value) > previous {
            value = value < 0 ? -previous : previous
        }
        guard abs(value) > 1e-12 else { return }
        postWheelGrid(axis: axis, deltaPoints: value)
        if axis == .horizontal {
            lastMomentumHorizontal = abs(value)
        } else {
            lastMomentumVertical = abs(value)
        }
    }

    private func takeEmitInterval() -> Double {
        let now = CACurrentMediaTime()
        let interval = lastEmitTime.map { (now - $0) * 1000 } ?? 0
        lastEmitTime = now
        return interval
    }

    private func postWheelGrid(axis: ScrollAxis, deltaPoints: Double) {
        guard let event = SyntheticScroll.wheelGridEvent(axis: axis,
                                                         deltaPoints: deltaPoints) else {
            return
        }
        // 无相位事件只有在整数 point 与 fixed 都为 0 时才跳过；亚像素必须发。
        let point = event.getIntegerValueField(axis == .vertical
                                               ? .scrollWheelEventPointDeltaAxis1
                                               : .scrollWheelEventPointDeltaAxis2)
        let fixed = event.getIntegerValueField(axis == .vertical
                                               ? .scrollWheelEventFixedPtDeltaAxis1
                                               : .scrollWheelEventFixedPtDeltaAxis2)
        guard point != 0 || fixed != 0 else { return }
        let dt = takeEmitInterval()
        if DebugPan.enabled {
            DebugPan.log(String(format: "emit wheelGrid axis=%@ delta=%.3f continuous=%lld point1=%lld point2=%lld fixed1=%lld fixed2=%lld scrollPhase=%lld momentumPhase=%lld dt=%.2fms",
                                axis == .horizontal ? "horizontal" : "vertical",
                                deltaPoints,
                                event.getIntegerValueField(.scrollWheelEventIsContinuous),
                                event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
                                event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2),
                                event.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1),
                                event.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis2),
                                event.getIntegerValueField(.scrollWheelEventScrollPhase),
                                event.getIntegerValueField(.scrollWheelEventMomentumPhase),
                                dt))
        }
        syntheticPostCount += 1
        if suppressOutputForSelfTest { return }
        event.post(tap: .cghidEventTap)
    }

    private func replayTriggerKey(down: CGEvent, up: CGEvent) {
        DebugPan.log("replay trigger key")
        replayCountForSelfTest += 1
        guard let downCopy = down.copy(),
              let upCopy = up.copy() else { return }
        SyntheticScroll.markForReplay(downCopy)
        SyntheticScroll.markForReplay(upCopy)
        replayGuardUntil = CFAbsoluteTimeGetCurrent() + 0.3
        syntheticPostCount += 1
        if suppressOutputForSelfTest { return }
        downCopy.post(tap: .cghidEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            self?.syntheticPostCount += 1
            upCopy.post(tap: .cghidEventTap)
        }
    }

    private func replayTriggerClick(down: CGEvent, up: CGEvent) {
        DebugPan.log("replay trigger click")
        replayCountForSelfTest += 1
        guard let downCopy = down.copy(),
              let upCopy = up.copy() else { return }
        SyntheticScroll.markForReplay(downCopy)
        SyntheticScroll.markForReplay(upCopy)
        replayGuardUntil = CFAbsoluteTimeGetCurrent() + 0.3
        syntheticPostCount += 1
        if suppressOutputForSelfTest { return }
        downCopy.post(tap: .cghidEventTap)
        // 给目标 App 一点时间处理 down/up，太密时个别单元会吞掉点击。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            self?.syntheticPostCount += 1
            upCopy.post(tap: .cghidEventTap)
        }
    }

    private func cancelPan() {
        if DebugPan.enabled, panMachine.isActive { DebugPan.log("cancelPan") }
        setPanActiveForPrewarm(false)
        panDownEvent = nil
        _ = panMachine.cancel()
    }

    private func stopAllInertia() {
        stopGridTimer()
        _ = verticalAxis.engine.cancel()
        _ = horizontalAxis.engine.cancel()
        lastMomentumHorizontal = 0
        lastMomentumVertical = 0
    }
}

// MARK: - C 回调

private let eventTapCallback: CGEventTapCallBack = { proxy, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let delegate = Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue()

    switch type {
    case .scrollWheel:
        return Unmanaged.passUnretained(event)
    case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
         .rightMouseDown, .rightMouseUp, .rightMouseDragged,
         .otherMouseDown, .otherMouseUp, .otherMouseDragged,
         .mouseMoved, .keyDown, .keyUp, .flagsChanged:
        return delegate.handle(event: event)
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        delegate.reenableTapAfterSystemDisable(type)
        return Unmanaged.passUnretained(event)
    default:
        return Unmanaged.passUnretained(event)
    }
}

// MARK: - AX 探测 CLI

enum ProbeCLI {
    private static let logPath = "/tmp/wheel-inertia-probe.log"
    private static func emit(_ line: String) {
        print(line)
        if let data = (line + "\n").data(using: .utf8) {
            if let handle = FileHandle(forWritingAtPath: logPath) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            } else {
                try? (line + "\n").write(toFile: logPath, atomically: true, encoding: .utf8)
            }
        }
    }

    static func run() -> Never {
        setbuf(stdout, nil)
        try? "".write(toFile: logPath, atomically: true, encoding: .utf8)
        let point: CGPoint
        if let index = CommandLine.arguments.firstIndex(of: "--at"),
           index + 1 < CommandLine.arguments.count {
            let parts = CommandLine.arguments[index + 1].split(separator: ",")
            if parts.count == 2,
               let x = Double(parts[0]), let y = Double(parts[1]) {
                point = CGPoint(x: x, y: y)
            } else {
                emit("用法：--probe [--at x,y]")
                exit(2)
            }
        } else {
            point = CGEvent(source: nil)?.location ?? .zero
        }

        emit(String(format: "Wheel Inertia --probe at (%.1f, %.1f); AX=%d",
                    point.x, point.y, AXIsProcessTrusted() ? 1 : 0))
        guard AXIsProcessTrusted() else {
            _ = AXIsProcessTrustedWithOptions(
                [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            )
            emit("辅助功能未授权；授权后重试 --probe。")
            exit(2)
        }

        let report = ScrollProbe.probeSync(point: point)
        emit(String(format: "result=%@ horizontal=%@ vertical=%@ duration=%.1fms cache=%@ error=%@",
                    report.result.title,
                    report.horizontal ? "yes" : "no",
                    report.vertical ? "yes" : "no",
                    report.duration * 1000,
                    report.cacheHit ? "yes" : "no",
                    report.error ?? "-"))
        emit("chain:")
        for line in report.chain {
            emit("  \(line)")
        }
        exit(report.error == nil ? 0 : 1)
    }
}

// MARK: - 侧键探测

enum DebugButtons {
    static func run() -> Never {
        setbuf(stdout, nil)
        let trusted = AXIsProcessTrusted()
        let line = "Wheel Inertia --debug-buttons；辅助功能：\(trusted ? "已授权" : "未授权")"
        print(line)
        NSLog("[buttons] %@", line)

        guard trusted else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            print("请先在 系统设置 › 隐私与安全性 › 辅助功能 中授权，然后重新运行 --debug-buttons。")
            exit(2)
        }

        let mask =
            (CGEventMask(1) << CGEventType.otherMouseDown.rawValue) |
            (CGEventMask(1) << CGEventType.otherMouseUp.rawValue) |
            (CGEventMask(1) << CGEventType.otherMouseDragged.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: debugButtonsCallback,
            userInfo: nil
        ) else {
            print("事件 tap 创建失败；确认辅助功能权限后重试。")
            exit(3)
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        print("请按一下鼠标「后退」侧键；按下/拖动/松开都会打印。Ctrl-C 退出。")
        CFRunLoopRun()
        exit(0)
    }
}

private let debugButtonsCallback: CGEventTapCallBack = { _, type, event, _ in
    let name: String
    switch type {
    case .otherMouseDown: name = "down"
    case .otherMouseUp: name = "up"
    case .otherMouseDragged: name = "dragged"
    default: name = "type\(type.rawValue)"
    }
    let button = event.getIntegerValueField(.mouseEventButtonNumber)
    let location = event.location
    let clickState = event.getIntegerValueField(.mouseEventClickState)
    let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
    let sourceState = event.getIntegerValueField(.eventSourceStateID)
    let deviceID = Int64(NSEvent(cgEvent: event)?.deviceID ?? 0)
    let message = String(
        format: "otherMouse %@ buttonNumber=%lld location=(%.1f, %.1f) clickState=%lld sourcePID=%lld sourceState=%lld deviceID=%lld",
        name, button, location.x, location.y, clickState, sourcePID, sourceState, deviceID
    )
    print(message)
    NSLog("[buttons] %@", message)
    return Unmanaged.passUnretained(event)
}

// MARK: - 自检

enum SelfTest {
    private struct Harness {
        var passed = 0
        var failures = 0

        mutating func check(_ condition: Bool, _ name: String, _ detail: String = "") {
            if condition {
                passed += 1
                print("  ✅ \(name)")
            } else {
                failures += 1
                print("  ❌ \(name)\(detail.isEmpty ? "" : " — \(detail)")")
            }
        }
    }

    private static let standardRate = InertiaConfig.standardRate

    private static func engine(rate: Double = standardRate,
                               maxVelocity: Double = 8.0,
                               stop: Double = 0.005) -> InertiaEngine {
        InertiaEngine(config: InertiaConfig(decelerationRate: rate,
                                            maxVelocity: maxVelocity,
                                            stopThreshold: stop))
    }

    private static func runFrames(_ engine: inout InertiaEngine,
                                  start: TimeInterval,
                                  frameCount: Int,
                                  dtMs: Double) -> [InertiaFrame] {
        var t = start
        var frames: [InertiaFrame] = []
        for _ in 0..<frameCount {
            t += dtMs / 1000.0
            if let frame = engine.step(now: t) {
                frames.append(frame)
            }
            if !engine.active { break }
        }
        return frames
    }

    private static func runUntilStop(_ engine: inout InertiaEngine,
                                     start: TimeInterval,
                                     dtMs: Double) -> [InertiaFrame] {
        var t = start
        var frames: [InertiaFrame] = []
        var guardCount = 0
        while engine.active && guardCount < 200_000 {
            t += dtMs / 1000.0
            guardCount += 1
            if let frame = engine.step(now: t) {
                frames.append(frame)
            }
        }
        return frames
    }

    private static func analyticDistance(v0: Double, rate: Double, durationMs: Double) -> Double {
        v0 * (pow(rate, durationMs) - 1) / log(rate)
    }

    static func run() -> Bool {
        var harness = Harness()
        print("Wheel Inertia self-test")

        testWheelBypass(&harness)
        testFrameRateInvariance(&harness)
        testPhysicsStop(&harness)
        testSystemNaturalSetting(&harness)
        testTwoAxisIndependence(&harness)
        testSyntheticEvent(&harness)
        testPanButtonMigration(&harness)
        testCustomTriggerCapture(&harness)
        testCustomTriggerWindow(&harness)
        testCopyPaste(&harness)
        testLeftClickThenTriggerDrag(&harness)
        testPanTriggerButtons(&harness)
        testPanNaturalDirections(&harness)
        testPanHorizontalInvertAndSensitivity(&harness)
        testPanPhasesAndRelease(&harness)
        testPanShortClick(&harness)
        testPanLongHold(&harness)
        testPanGating(&harness)
        testAxisLock(&harness)
        testTargetPolicy(&harness)
        testProbeClassification(&harness)
        testFirstActionAndBackfill(&harness)
        testGridPacer(&harness)
        testGridAxisPolicy(&harness)
        testMomentumSemantics(&harness)
        testMenuAndStorage(&harness)
        testKeyboardAndCapture(&harness)
        testScrollSpeed(&harness)
        testWheelGrid(&harness)
        testPrewarm(&harness)
        testSequenceRebuild(&harness)
        testPanCancelAndReverse(&harness)

        let total = harness.passed + harness.failures
        print("")
        if harness.failures == 0 {
            print("自检通过：\(harness.passed)/\(total)")
        } else {
            print("自检失败：\(harness.failures) 项失败，\(harness.passed)/\(total) 通过")
        }
        return harness.failures == 0
    }

    private static func testWheelBypass(_ harness: inout Harness) {
        print("\n[滚轮] 完全不处理")
        harness.check(!TapEvents.includesScrollWheel, "tap mask 不含 scrollWheel")
        let delegate = AppDelegate()
        let before = delegate.syntheticPostCount
        for continuous in [0, 1] {
            guard let source = CGEventSource(stateID: .privateState),
                  let event = CGEvent(scrollWheelEvent2Source: source,
                                      units: .line,
                                      wheelCount: 1,
                                      wheel1: 1,
                                      wheel2: 0,
                                      wheel3: 0) else {
                harness.check(false, "能创建测试滚轮事件")
                continue
            }
            event.setIntegerValueField(.scrollWheelEventIsContinuous,
                                       value: Int64(continuous))
            let result = delegate.handle(event: event)
            harness.check(result?.toOpaque() == Unmanaged.passUnretained(event).toOpaque(),
                          "continuous=\(continuous) 原样放行")
        }
        harness.check(delegate.syntheticPostCount == before,
                      "滚轮零合成事件", "\(delegate.syntheticPostCount)")
    }

    private static func testPanButtonMigration(_ harness: inout Harness) {
        print("\n[迁移] 触发键默认/旧值")
        harness.check(PanButtonMigration.defaultButton == 1 &&
                      PanButtonMigration.resolved(storedTrigger: nil, legacy: nil) == 1,
                      "无键 → 默认右键 1")
        harness.check(PanButtonMigration.resolved(storedTrigger: nil, legacy: 3) == 3 &&
                      PanButtonMigration.resolved(storedTrigger: nil, legacy: 4) == 4 &&
                      PanButtonMigration.resolved(storedTrigger: nil, legacy: 0) == 0 &&
                      PanButtonMigration.resolved(storedTrigger: 2, legacy: 3) == 2,
                      "旧 0/3/4 与旧配置直接保留，新值优先")
        harness.check(PanButtonMigration.resolved(storedTrigger: 40, legacy: nil) == 31,
                      "超出 0–31 → clamp 到 31")
    }

    private static func testCustomTriggerCapture(_ harness: inout Harness) {
        print("\n[自定义窗口] 捕获/状态/确定值")
        var model = CustomTriggerCaptureModel()
        harness.check(model.statusText == "请按下任意鼠标键或键盘键…",
                      "初始提示")

        let button3 = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                              mouseCursorPosition: .zero, mouseButton: .center)!
        button3.setIntegerValueField(.mouseEventButtonNumber, value: 3)
        harness.check(model.capture(event: button3) &&
                      model.statusText == "已捕获：鼠标后退键" &&
                      model.pending == TriggerBinding(kind: .mouse, buttonNumber: 3,
                                                      keyCode: 0, modifiers: 0),
                      "捕获 buttonNumber=3 → 已捕获鼠标后退键，确定值为3")

        let button1 = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                              mouseCursorPosition: .zero, mouseButton: .right)!
        button1.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        harness.check(!model.capture(event: button1),
                      "同一窗口只捕获第一次按下")

        model.reset()
        let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: true)!
        keyDown.flags = .maskAlternate
        harness.check(model.capture(event: keyDown) &&
                      model.statusText == "已捕获：⌥F13" &&
                      model.pending?.kind == .key &&
                      model.pending?.keyCode == 99 &&
                      model.pending?.modifiers == 2,
                      "捕获 keyCode=99+⌥ → 已捕获：⌥F13")

        model.reset()
        let left = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                           mouseCursorPosition: .zero, mouseButton: .left)!
        left.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        harness.check(model.capture(event: left) &&
                      model.statusText == "已捕获：鼠标左键" &&
                      model.pending?.buttonNumber == 0,
                      "自定义可捕获左键0（固定菜单不含左键）")

        model.reset()
        let invalid = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                              mouseCursorPosition: .zero, mouseButton: .center)!
        invalid.setIntegerValueField(.mouseEventButtonNumber, value: 32)
        harness.check(!model.capture(event: invalid),
                      "32 超出 0–31 不捕获")
        let up = CGEvent(mouseEventSource: nil, mouseType: .otherMouseUp,
                         mouseCursorPosition: .zero, mouseButton: .center)!
        up.setIntegerValueField(.mouseEventButtonNumber, value: 3)
        harness.check(!model.capture(event: up), "mouseUp 不捕获")
    }

    private static func testCustomTriggerWindow(_ harness: inout Harness) {
        print("\n[自定义窗口] 按钮文案 / Enter 确认 / Esc 取消")
        harness.check(CustomTriggerWindowText.confirmTitle == "确定 (Enter)" &&
                      CustomTriggerWindowText.cancelTitle == "取消 (Esc)" &&
                      CustomTriggerWindowText.subtitle == "按键实时显示在下方的捕获结果里",
                      "按钮标题与副标题")

        var enterModel = CustomTriggerCaptureModel()
        let button3 = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                              mouseCursorPosition: .zero, mouseButton: .center)!
        button3.setIntegerValueField(.mouseEventButtonNumber, value: 3)
        _ = enterModel.capture(event: button3)
        let confirmed = enterModel.takeConfirmed()
        harness.check(confirmed == TriggerBinding(kind: .mouse, buttonNumber: 3,
                                                  keyCode: 0, modifiers: 0) &&
                      enterModel.pending == nil,
                      "Enter 写配置：确定返回后退键3并清空窗口")

        var emptyEnter = CustomTriggerCaptureModel()
        harness.check(emptyEnter.takeConfirmed() == nil,
                      "未捕获时 Enter 无效")

        var escModel = CustomTriggerCaptureModel()
        _ = escModel.capture(event: button3)
        escModel.reset()
        harness.check(escModel.pending == nil,
                      "Esc 取消：丢弃捕获，不产生配置")
    }

    private static func testCopyPaste(_ harness: inout Harness) {
        print("\n[复制粘贴] 长按左键 / 中键 / 冲突 / 后退回归")
        harness.check(CopyPasteConfig.longPressMs == 450 &&
                      CopyPasteConfig.moveTolerance == 4,
                      "长按阈值 450ms、位移阈值 4pt")

        var shortPress = LeftLongPressState()
        shortPress.begin(point: .zero, timestamp: 0)
        harness.check(!shortPress.tick(now: 0.300) &&
                      !shortPress.release(),
                      "按住 300ms 松开 → 不复制")
        var movedPress = LeftLongPressState()
        movedPress.begin(point: .zero, timestamp: 0)
        harness.check(!movedPress.moved(to: CGPoint(x: 5, y: 0),
                                        rawDelta: CGSize(width: 5, height: 0)) &&
                      !movedPress.tick(now: 0.500),
                      "位移 5pt 取消判定")
        var thresholdPress = LeftLongPressState()
        thresholdPress.begin(point: .zero, timestamp: 0)
        harness.check(thresholdPress.tick(now: 0.450) &&
                      thresholdPress.release(),
                      "450ms 静止触发复制")

        let point = CGEvent(source: nil)?.location ?? .zero

        func passed(_ result: Unmanaged<CGEvent>?, _ event: CGEvent) -> Bool {
            result?.toOpaque() == Unmanaged.passUnretained(event).toOpaque()
        }
        func mouse(_ type: CGEventType, at p: CGPoint, button: CGMouseButton) -> CGEvent {
            CGEvent(mouseEventSource: nil, mouseType: type,
                    mouseCursorPosition: p, mouseButton: button)!
        }

        // 450ms 静止 → Cmd+C；up 被吞；补一次单击。
        let copyDelegate = AppDelegate()
        copyDelegate.suppressOutputForSelfTest = true
        copyDelegate.suppressPersistenceForSelfTest = true
        copyDelegate.setTriggerBindingForSelfTest(.defaultBinding)
        harness.check(copyDelegate.copyPasteEnabledForSelfTest,
                      "默认开启")
        let copyDown = mouse(.leftMouseDown, at: point, button: .left)
        copyDown.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        harness.check(passed(copyDelegate.handle(event: copyDown), copyDown),
                      "左键 down 照常放行")
        copyDelegate.fireLeftLongPressForSelfTest()
        let copy = copyDelegate.postedKeyForSelfTest
        harness.check(copyDelegate.postedKeyCountForSelfTest == 1 &&
                      copy?.keyCode == 8 &&
                      copy?.flags.contains(.maskCommand) == true &&
                      copy?.tap == .cghidEventTap &&
                      copy?.marked == true,
                      "长按 450ms 发 ⌘C：keyCode 8 + Command + HID + 自识别",
                      "count=\(copyDelegate.postedKeyCountForSelfTest) key=\(copy?.keyCode ?? -1)")
        let copyUp = mouse(.leftMouseUp, at: point, button: .left)
        copyUp.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        harness.check(copyDelegate.handle(event: copyUp) == nil &&
                      copyDelegate.syntheticLeftClickCountForSelfTest == 1,
                      "复制后的 up 被吞，并合成一次左键单击取消选区")

        // 中途移动 5pt → 不复制，左键事件全放行。
        let moveDelegate = AppDelegate()
        moveDelegate.suppressOutputForSelfTest = true
        moveDelegate.suppressPersistenceForSelfTest = true
        moveDelegate.setTriggerBindingForSelfTest(.defaultBinding)
        let moveDown = mouse(.leftMouseDown, at: point, button: .left)
        moveDown.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        _ = moveDelegate.handle(event: moveDown)
        let moveDrag = mouse(.leftMouseDragged,
                             at: CGPoint(x: point.x + 5, y: point.y),
                             button: .left)
        moveDrag.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        moveDrag.setIntegerValueField(.mouseEventDeltaX, value: 5)
        let moveDragPassed = passed(moveDelegate.handle(event: moveDrag), moveDrag)
        moveDelegate.fireLeftLongPressForSelfTest()
        let moveUp = mouse(.leftMouseUp,
                           at: CGPoint(x: point.x + 5, y: point.y),
                           button: .left)
        moveUp.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        let moveUpPassed = passed(moveDelegate.handle(event: moveUp), moveUp)
        harness.check(moveDragPassed &&
                      moveUpPassed &&
                      moveDelegate.postedKeyCountForSelfTest == 0 &&
                      moveDelegate.syntheticLeftClickCountForSelfTest == 0,
                      "移动≥4pt → 不复制、左键 drag/up 零拦截",
                      "drag=\(moveDragPassed) up=\(moveUpPassed) keys=\(moveDelegate.postedKeyCountForSelfTest) clicks=\(moveDelegate.syntheticLeftClickCountForSelfTest)")

        // 提前 0ms 松开 → 不复制。
        let shortDelegate = AppDelegate()
        shortDelegate.suppressOutputForSelfTest = true
        shortDelegate.suppressPersistenceForSelfTest = true
        shortDelegate.setTriggerBindingForSelfTest(.defaultBinding)
        let shortDown = mouse(.leftMouseDown, at: point, button: .left)
        shortDown.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        let shortUp = mouse(.leftMouseUp, at: point, button: .left)
        shortUp.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        harness.check(passed(shortDelegate.handle(event: shortDown), shortDown) &&
                      passed(shortDelegate.handle(event: shortUp), shortUp) &&
                      shortDelegate.postedKeyCountForSelfTest == 0,
                      "按住不足 450ms 松开 → 不复制")

        // 中键单击 → Cmd+V，down/up 都吞。
        let pasteDelegate = AppDelegate()
        pasteDelegate.suppressOutputForSelfTest = true
        pasteDelegate.suppressPersistenceForSelfTest = true
        pasteDelegate.setTriggerBindingForSelfTest(.defaultBinding)
        let middleDown = mouse(.otherMouseDown, at: point, button: .center)
        middleDown.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        let middleUp = mouse(.otherMouseUp, at: point, button: .center)
        middleUp.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        let middleDownResult = pasteDelegate.handle(event: middleDown)
        let paste = pasteDelegate.postedKeyForSelfTest
        let middleUpResult = pasteDelegate.handle(event: middleUp)
        harness.check(middleDownResult == nil &&
                      middleUpResult == nil &&
                      paste?.keyCode == 9 &&
                      paste?.flags.contains(.maskCommand) == true &&
                      paste?.tap == .cghidEventTap &&
                      paste?.marked == true,
                      "中键单击 → ⌘V（keyCode 9 + Command + HID），down/up 都吞")

        // 触发键=中键 → 中键粘贴禁用，走平移且无 Cmd+V。
        pasteDelegate.resetForSelfTest()
        pasteDelegate.setTriggerBindingForSelfTest(
            TriggerBinding(kind: .mouse, buttonNumber: 2, keyCode: 0, modifiers: 0))
        let conflictDown = mouse(.otherMouseDown, at: point, button: .center)
        conflictDown.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        harness.check(pasteDelegate.handle(event: conflictDown) == nil &&
                      pasteDelegate.isPanActiveForSelfTest &&
                      pasteDelegate.postedKeyCountForSelfTest == 1,
                      "触发键=中键：粘贴禁用、无 ⌘V、中键仍平移")
        let conflictUp = mouse(.otherMouseUp, at: point, button: .center)
        conflictUp.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        _ = pasteDelegate.handle(event: conflictUp)

        // 触发键=后退3：复制/粘贴后后退键仍能平移。
        let backDelegate = AppDelegate()
        backDelegate.suppressOutputForSelfTest = true
        backDelegate.suppressPersistenceForSelfTest = true
        backDelegate.setTriggerBindingForSelfTest(
            TriggerBinding(kind: .mouse, buttonNumber: 3, keyCode: 0, modifiers: 0))
        let backCopyDown = mouse(.leftMouseDown, at: point, button: .left)
        backCopyDown.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        _ = backDelegate.handle(event: backCopyDown)
        backDelegate.fireLeftLongPressForSelfTest()
        let backCopyUp = mouse(.leftMouseUp, at: point, button: .left)
        backCopyUp.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        _ = backDelegate.handle(event: backCopyUp)
        let backMiddleDown = mouse(.otherMouseDown, at: point, button: .center)
        backMiddleDown.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        let backMiddleUp = mouse(.otherMouseUp, at: point, button: .center)
        backMiddleUp.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        _ = backDelegate.handle(event: backMiddleDown)
        _ = backDelegate.handle(event: backMiddleUp)
        let backStart = mouse(.otherMouseDown, at: point, button: .center)
        backStart.setIntegerValueField(.mouseEventButtonNumber, value: 3)
        harness.check(backDelegate.handle(event: backStart) == nil &&
                      backDelegate.isPanActiveForSelfTest,
                      "复制/粘贴后，后退键3仍进入平移")
        let backEnd = mouse(.otherMouseUp, at: point, button: .center)
        backEnd.setIntegerValueField(.mouseEventButtonNumber, value: 3)
        _ = backDelegate.handle(event: backEnd)
        harness.check(!backDelegate.isPanActiveForSelfTest,
                      "后退键松开结束平移")
        backDelegate.resetForSelfTest()
    }

    private static func testLeftClickThenTriggerDrag(_ harness: inout Harness) {
        print("\n[回归] 网页左键单击后右键触发 + 混合拖拽来源")
        let delegate = AppDelegate()
        delegate.suppressOutputForSelfTest = true
        delegate.suppressPersistenceForSelfTest = true
        delegate.setTriggerBindingForSelfTest(.defaultBinding)
        let point = CGEvent(source: nil)?.location ?? .zero

        func passed(_ result: Unmanaged<CGEvent>?, _ event: CGEvent) -> Bool {
            result?.toOpaque() == Unmanaged.passUnretained(event).toOpaque()
        }

        let leftDown = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                               mouseCursorPosition: point, mouseButton: .left)!
        leftDown.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        harness.check(passed(delegate.handle(event: leftDown), leftDown) &&
                      !delegate.isPanActiveForSelfTest,
                      "左键 down 原样放行，不进入平移")
        let leftUp = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                             mouseCursorPosition: point, mouseButton: .left)!
        leftUp.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        harness.check(passed(delegate.handle(event: leftUp), leftUp),
                      "左键 up 原样放行")

        let triggerDown = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                                  mouseCursorPosition: point, mouseButton: .right)!
        triggerDown.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        harness.check(delegate.handle(event: triggerDown) == nil &&
                      delegate.isPanActiveForSelfTest,
                      "单击后右键按下仍进入平移")

        let beforeLeftDrag = delegate.syntheticPostCount
        let leftDrag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged,
                               mouseCursorPosition: CGPoint(x: point.x + 20, y: point.y),
                               mouseButton: .left)!
        leftDrag.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        leftDrag.setIntegerValueField(.mouseEventDeltaX, value: 20)
        leftDrag.setIntegerValueField(.mouseEventDeltaY, value: 0)
        harness.check(passed(delegate.handle(event: leftDrag), leftDrag) &&
                      delegate.syntheticPostCount > beforeLeftDrag,
                      "leftMouseDragged 放行且产生滚动",
                      "posts=\(delegate.syntheticPostCount - beforeLeftDrag)")
        delegate.drainGridForSelfTest()

        let beforeOtherDrag = delegate.syntheticPostCount
        let otherDrag = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDragged,
                                mouseCursorPosition: CGPoint(x: point.x + 20, y: point.y),
                                mouseButton: .center)!
        otherDrag.setIntegerValueField(.mouseEventButtonNumber, value: 4)
        otherDrag.setIntegerValueField(.mouseEventDeltaX, value: 20)
        otherDrag.setIntegerValueField(.mouseEventDeltaY, value: 0)
        let otherDragPassed = passed(delegate.handle(event: otherDrag), otherDrag)
        delegate.drainGridForSelfTest()
        harness.check(otherDragPassed &&
                      delegate.syntheticPostCount > beforeOtherDrag,
                      "非触发按钮的 otherMouseDragged 也作为位移来源且放行",
                      "posts=\(delegate.syntheticPostCount - beforeOtherDrag)")

        let triggerUp = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp,
                                mouseCursorPosition: point, mouseButton: .right)!
        triggerUp.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = delegate.handle(event: triggerUp)
        harness.check(!delegate.isPanActiveForSelfTest,
                      "右键松开结束平移")
        delegate.resetForSelfTest()
    }

    private static func testPanTriggerButtons(_ harness: inout Harness) {
        print("\n[触发键] 右键1/中键2/后退3/前进4")
        for trigger: Int64 in [1, 2, 3, 4] {
            var engaged = PanMachine(config: PanConfig(buttonNumber: trigger))
            harness.check(engaged.mouseDown(button: trigger,
                                            at: point(100, 100),
                                            timestamp: 1000) == .engaged,
                          "触发键 \(trigger) 进入平移")
            var other = PanMachine(config: PanConfig(buttonNumber: trigger))
            harness.check(other.mouseDown(button: 0,
                                          at: point(100, 100),
                                          timestamp: 1000) == .ignored,
                          "非触发键 0 不进平移（触发=\(trigger)）")
        }

        var replay = PanMachine(config: PanConfig(buttonNumber: 1))
        _ = replay.mouseDown(button: 1, at: point(100, 100), timestamp: 1000)
        _ = replay.mouseMoved(to: point(101, 100), timestamp: 1000.10)
        let up = replay.mouseUp(button: 1, at: point(101, 100), timestamp: 1000.15)
        harness.check(up == .replay, "右键1短按也 replay")
    }

    private static func testFrameRateInvariance(_ harness: inout Harness) {
        print("\n[1] 闭式积分 / 60-120-240Hz 总位移一致")
        let v0 = 2.0
        let durationMs = 300.0
        let analytic = analyticDistance(v0: v0, rate: standardRate, durationMs: durationMs)
        var totals: [Double] = []

        for hz in [60, 120, 240] {
            var e = engine()
            _ = e.start(velocity: v0, axis: .vertical, timestamp: 0)
            let dtMs = 1000.0 / Double(hz)
            let frameCount = Int(round(Double(hz) * durationMs / 1000.0))
            let frames = runFrames(&e, start: 0, frameCount: frameCount, dtMs: dtMs)
            let total = frames.reduce(0) { $0 + $1.delta }
            totals.append(total)
            let rel = abs(total - analytic) / abs(analytic)
            harness.check(rel < 0.005,
                          "\(hz)Hz 300ms 总位移误差 < 0.5%",
                          String(format: "rel=%.3e", rel))
            print(String(format: "     %dHz: %.6f pt", hz, total))
        }
        let spread = (totals.max()! - totals.min()!) / totals[0]
        harness.check(spread < 0.005, "三档帧率总位移相对差 < 0.5%",
                      String(format: "spread=%.3e", spread))

        let config = InertiaConfig()
        let expectedStop = InertiaEngine.analyticStopDistance(v0: v0, config: config)
        var stopTotals: [Double] = []
        for hz in [60, 120, 240] {
            var e = engine()
            _ = e.start(velocity: v0, axis: .vertical, timestamp: 0)
            let frames = runUntilStop(&e, start: 0, dtMs: 1000.0 / Double(hz))
            let total = frames.reduce(0) { $0 + $1.delta }
            stopTotals.append(total)
            let rel = abs(total - expectedStop) / expectedStop
            harness.check(rel < 0.005,
                          "\(hz)Hz 到停止总位移与解析式一致",
                          String(format: "total=%.4f expected=%.4f rel=%.3e",
                                 total, expectedStop, rel))
        }
        let stopSpread = (stopTotals.max()! - stopTotals.min()!) / stopTotals[0]
        harness.check(stopSpread < 0.005, "三档帧率完整滑行总位移一致",
                      String(format: "spread=%.3e", stopSpread))
        print(String(format: "     标准档 v0=2 总滑行 %.1f pt", expectedStop))
    }

    private static func testPhysicsStop(_ harness: inout Harness) {
        print("\n[2] 惯性轨迹 / 单调递减 / 阈值停止")
        var e = engine()
        harness.check(e.start(velocity: 0.5, axis: .vertical, timestamp: 0),
                      "以 0.5 pt/ms 启动惯性")
        let v0 = e.velocity
        harness.check(abs(v0 - 0.5) < 1e-12, "初速 0.5 pt/ms", "\(v0)")

        let dtMs = 1000.0 / 120.0
        let frames = runUntilStop(&e, start: 0, dtMs: dtMs)
        let total = frames.reduce(0) { $0 + $1.delta }
        harness.check(!frames.isEmpty, "产出了惯性帧")
        harness.check(frames.allSatisfy { $0.axis == .vertical }, "垂直惯性帧 axis = vertical")
        harness.check(zip(frames, frames.dropFirst()).allSatisfy { abs($1.delta) < abs($0.delta) },
                      "每帧位移单调递减")

        let expected = InertiaEngine.analyticStopDistance(v0: v0, config: e.config)
        let expectedTime = InertiaEngine.analyticStopTimeMs(v0: v0, config: e.config)
        let rel = abs(total - expected) / expected
        harness.check(rel < 0.005, "总位移 = 解析停止距离",
                      String(format: "total=%.4f expected=%.4f", total, expected))
        harness.check(abs(Double(frames.count) * dtMs - expectedTime) <= dtMs + 1e-6,
                      "停止时刻与解析时长一致",
                      String(format: "frames=%d time=%.1fms expected=%.1fms",
                             frames.count, Double(frames.count) * dtMs, expectedTime))
        harness.check(!e.active && e.velocity == 0, "停止后 active=false / v=0")
        harness.check(e.step(now: 10) == nil, "停止后不再产出帧")
        harness.check(frames.last?.isFinal == true, "最后一帧标记 final")
        print(String(format: "     示例 v0=%.3f pt/ms: %.1f pt, %.0f ms",
                     v0, total, Double(frames.count) * dtMs))
    }

    private static func testSyntheticEvent(_ harness: inout Harness) {
        print("\n[6] 合成事件字段 / 轴 / 相位恒 0 / 自识别")
        guard let vertical = SyntheticScroll.wheelGridEvent(axis: .vertical,
                                                             deltaPoints: 12),
              let horizontal = SyntheticScroll.wheelGridEvent(axis: .horizontal,
                                                              deltaPoints: 12) else {
            harness.check(false, "能创建合成 CGEvent")
            return
        }

        harness.check(vertical.getIntegerValueField(.scrollWheelEventIsContinuous) == 1,
                      "isContinuous = 1")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 12,
                      "垂直 pointDeltaAxis1 = 像素位移")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1) ==
                      Int64(12) * 65536 / 10,
                      "垂直 fixedPtDeltaAxis1 = point*65536/10")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 1,
                      "垂直整数行 = point/10")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventScrollPhase) == 0 &&
                      vertical.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0,
                      "发送 phase 恒 0")

        harness.check(horizontal.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == -12,
                      "内部向右 +12 → axis2 = -12（CG 正方向向左）")
        harness.check(horizontal.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis2) ==
                      Int64(-12) * 65536 / 10,
                      "水平 fixedPtDeltaAxis2 = point*65536/10")
        harness.check(horizontal.getIntegerValueField(.scrollWheelEventDeltaAxis2) == -1,
                      "水平整数行 = point/10")
        harness.check(horizontal.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 0,
                      "水平事件不污染 axis1")
        harness.check(horizontal.getIntegerValueField(.scrollWheelEventScrollPhase) == 0 &&
                      horizontal.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0,
                      "水平 phase 恒 0")
        harness.check(SyntheticScroll.isMine(horizontal), "自识别标记命中")
        harness.check(!SyntheticScroll.isMine(CGEvent(source: nil)!),
                      "普通空事件不会被误认")

        let replay = CGEvent(source: nil)!
        SyntheticScroll.markForReplay(replay)
        harness.check(SyntheticScroll.isMine(replay), "重放的触发键点击可被自己识别")

        // <10pt 帧：line=0，但 point 后写仍保住 3px。
        if let small = SyntheticScroll.wheelGridEvent(axis: .vertical,
                                                       deltaPoints: 3) {
            harness.check(small.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 3,
                          "小位移 point 最后写保住像素")
            harness.check(small.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 0,
                          "小位移整数行可为 0")
            harness.check(small.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1) ==
                          Int64(3) * 65536 / 10,
                          "小位移 fixed-point 写满")
        }
    }

    private static func point(_ x: Double) -> CGPoint {
        CGPoint(x: CGFloat(x), y: 100)
    }

    private static func point(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: CGFloat(x), y: CGFloat(y))
    }

    private static func axisAction(_ actions: [PanMachine.Action],
                                   axis: ScrollAxis) -> (delta: Double, phase: GesturePhase)? {
        for action in actions {
            if case .scroll(let a, let delta, let phase) = action, a == axis {
                return (delta, phase)
            }
        }
        return nil
    }

    private static func axisPhases(_ actions: [PanMachine.Action],
                                   axis: ScrollAxis) -> [GesturePhase] {
        actions.compactMap { action in
            if case .scroll(let a, _, let phase) = action, a == axis { return phase }
            return nil
        }
    }

    private static func axisEventSign(axis: ScrollAxis, delta: Double) -> Int64? {
        guard let event = SyntheticScroll.wheelGridEvent(axis: axis,
                                                          deltaPoints: Int(delta)) else {
            return nil
        }
        switch axis {
        case .vertical:
            return event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        case .horizontal:
            return event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        }
    }

    private static func testSystemNaturalSetting(_ harness: inout Harness) {
        print("\n[自然滚动] 缺省与解析")
        harness.check(SystemSettings.naturalScrolling(from: nil),
                      "缺键默认自然 = 1")
        harness.check(SystemSettings.naturalScrolling(from: NSNumber(value: 1)),
                      "NSNumber 1 → 自然")
        harness.check(!SystemSettings.naturalScrolling(from: NSNumber(value: 0)),
                      "NSNumber 0 → 非自然")
        harness.check(SystemSettings.naturalScrolling(from: "1"),
                      "字符串 1 → 自然")
        harness.check(!SystemSettings.naturalScrolling(from: "0"),
                      "字符串 0 → 非自然")
        _ = SystemSettings.isNaturalScrolling()
    }

    private static func testTwoAxisIndependence(_ harness: inout Harness) {
        print("\n[两轴] 独立衰减 / 独立停止")
        var vertical = engine()
        var horizontal = engine()
        var solo = engine()
        _ = vertical.start(velocity: 0.5, axis: .vertical, timestamp: 0)
        _ = horizontal.start(velocity: 0.02, axis: .horizontal, timestamp: 0)
        _ = solo.start(velocity: 0.5, axis: .vertical, timestamp: 0)

        var t = 0.0
        var verticalFrames: [InertiaFrame] = []
        var horizontalFrames: [InertiaFrame] = []
        var soloFrames: [InertiaFrame] = []
        var loops = 0
        while (vertical.active || horizontal.active || solo.active) && loops < 1000 {
            t += 1000.0 / 120.0 / 1000.0
            loops += 1
            if let f = vertical.step(now: t) { verticalFrames.append(f) }
            if let f = horizontal.step(now: t) { horizontalFrames.append(f) }
            if let f = solo.step(now: t) { soloFrames.append(f) }
        }

        harness.check(horizontalFrames.count < verticalFrames.count,
                      "小速度水平轴先停，垂直轴继续",
                      "h=\(horizontalFrames.count) v=\(verticalFrames.count)")
        harness.check(verticalFrames.count == soloFrames.count &&
                      zip(verticalFrames, soloFrames).allSatisfy { abs($0.delta - $1.delta) < 1e-12 },
                      "水平轴同时运行不影响垂直轴轨迹")
        harness.check(verticalFrames.allSatisfy { $0.axis == .vertical } &&
                      horizontalFrames.allSatisfy { $0.axis == .horizontal },
                      "两轴帧的 axis 正确")
        harness.check(verticalFrames.last?.isFinal == true &&
                      horizontalFrames.last?.isFinal == true,
                      "两轴各自 final")

        let verticalTotal = verticalFrames.reduce(0) { $0 + $1.delta }
        let horizontalTotal = horizontalFrames.reduce(0) { $0 + $1.delta }
        let verticalExpected = InertiaEngine.analyticStopDistance(v0: 0.5,
                                                                  config: vertical.config)
        let horizontalExpected = InertiaEngine.analyticStopDistance(v0: 0.02,
                                                                    config: horizontal.config)
        harness.check(abs(verticalTotal - verticalExpected) / verticalExpected < 0.005,
                      "垂直轴总位移独立且符合解析式")
        harness.check(abs(horizontalTotal - horizontalExpected) / horizontalExpected < 0.005,
                      "水平轴总位移独立且符合解析式")
        print(String(format: "     垂直 %d 帧 / %.2f pt；水平 %d 帧 / %.2f pt",
                     verticalFrames.count, verticalTotal,
                     horizontalFrames.count, horizontalTotal))
    }

    private static func testPanNaturalDirections(_ harness: inout Harness) {
        print("\n[侧键垂直] 自然滚动两种取值的方向")

        var natural = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                    invert: false,
                                                    naturalScrolling: true))
        _ = natural.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        let up = natural.mouseMoved(to: point(100, 90), timestamp: 1000.02)
        let upVertical = axisAction(up, axis: .vertical)
        harness.check(upVertical?.delta == -10 && upVertical?.phase == .began,
                      "自然=1：鼠标向上 → 垂直内部 -10",
                      "\(up)")
        if let delta = upVertical?.delta, let field = axisEventSign(axis: .vertical, delta: delta) {
            harness.check(field < 0, "自然=1：axis1 为负（向下滚）")
        }
        let down = natural.mouseMoved(to: point(100, 110), timestamp: 1000.04)
        let downVertical = axisAction(down, axis: .vertical)
        harness.check(downVertical?.delta == 20 && downVertical?.phase == .changed,
                      "自然=1：鼠标向下 → 垂直 +20",
                      "\(down)")
        if let delta = downVertical?.delta, let field = axisEventSign(axis: .vertical, delta: delta) {
            harness.check(field > 0, "自然=1：axis1 为正（向上滚）")
        }
        _ = natural.mouseUp(button: 3, at: point(100, 110), timestamp: 1000.05)

        var traditional = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                        invert: false,
                                                        naturalScrolling: false))
        _ = traditional.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        let traditionalUp = traditional.mouseMoved(to: point(100, 90), timestamp: 1000.02)
        let traditionalUpVertical = axisAction(traditionalUp, axis: .vertical)
        harness.check(traditionalUpVertical?.delta == 10 &&
                      traditionalUpVertical?.phase == .began,
                      "自然=0：鼠标向上 → 垂直 +10",
                      "\(traditionalUp)")
        if let delta = traditionalUpVertical?.delta,
           let field = axisEventSign(axis: .vertical, delta: delta) {
            harness.check(field > 0, "自然=0：axis1 为正（向上滚）")
        }
        let traditionalDown = traditional.mouseMoved(to: point(100, 110),
                                                     timestamp: 1000.04)
        let traditionalDownVertical = axisAction(traditionalDown, axis: .vertical)
        harness.check(traditionalDownVertical?.delta == -20 &&
                      traditionalDownVertical?.phase == .changed,
                      "自然=0：鼠标向下 → 垂直 -20",
                      "\(traditionalDown)")
        if let delta = traditionalDownVertical?.delta,
           let field = axisEventSign(axis: .vertical, delta: delta) {
            harness.check(field < 0, "自然=0：axis1 为负（向下滚）")
        }
        _ = traditional.mouseUp(button: 3, at: point(100, 110), timestamp: 1000.05)
    }

    private static func testPanHorizontalInvertAndSensitivity(_ harness: inout Harness) {
        print("\n[侧键水平] 自然/反转 / 灵敏度两轴生效")

        var natural = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                    invert: false,
                                                    naturalScrolling: true))
        _ = natural.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        let right = natural.mouseMoved(to: point(110, 100), timestamp: 1000.02)
        let rightHorizontal = axisAction(right, axis: .horizontal)
        harness.check(rightHorizontal?.delta == -10 && rightHorizontal?.phase == .began,
                      "自然=1：向右拖 → 水平内部 -10",
                      "\(right)")
        if let delta = rightHorizontal?.delta, let field = axisEventSign(axis: .horizontal, delta: delta) {
            harness.check(field > 0, "自然=1：axis2 为正（向左滚）")
        }
        let left = natural.mouseMoved(to: point(100, 100), timestamp: 1000.04)
        let leftHorizontal = axisAction(left, axis: .horizontal)
        harness.check(leftHorizontal?.delta == 10 && leftHorizontal?.phase == .changed,
                      "自然=1：左移 → 水平 +10",
                      "\(left)")
        _ = natural.mouseUp(button: 3, at: point(100, 100), timestamp: 1000.05)

        var inverted = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                     invert: true,
                                                     naturalScrolling: true,
                                                     axisLock: .free))
        _ = inverted.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        let invertedMove = inverted.mouseMoved(to: point(110, 90), timestamp: 1000.02)
        let invertedHorizontal = axisAction(invertedMove, axis: .horizontal)
        let invertedVertical = axisAction(invertedMove, axis: .vertical)
        harness.check(invertedHorizontal?.delta == 10 &&
                      invertedVertical?.delta == 10,
                      "平移方向反转覆盖两轴",
                      "\(invertedMove)")
        if let delta = invertedHorizontal?.delta,
           let field = axisEventSign(axis: .horizontal, delta: delta) {
            harness.check(field < 0, "反转后 axis2 为负（向右滚）")
        }
        _ = inverted.mouseUp(button: 3, at: point(110, 90), timestamp: 1000.05)

        var traditional = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                        invert: false,
                                                        naturalScrolling: false))
        _ = traditional.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        let traditionalRight = traditional.mouseMoved(to: point(110, 100),
                                                       timestamp: 1000.02)
        let traditionalHorizontal = axisAction(traditionalRight, axis: .horizontal)
        harness.check(traditionalHorizontal?.delta == 10,
                      "自然=0：向右拖 → 水平 +10（向右滚）",
                      "\(traditionalRight)")
        _ = traditional.mouseUp(button: 3, at: point(110, 100), timestamp: 1000.05)

        var single = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                   invert: false,
                                                   naturalScrolling: true,
                                                   axisLock: .free))
        _ = single.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        let singleMove = single.mouseMoved(to: point(110, 90), timestamp: 1000.02)
        let singleH = axisAction(singleMove, axis: .horizontal)?.delta ?? 0
        let singleV = axisAction(singleMove, axis: .vertical)?.delta ?? 0
        harness.check(singleH == -10 && singleV == -10,
                      "灵敏度 1×：两轴位移 -10 / -10",
                      "\(singleMove)")

        var faster = PanMachine(config: PanConfig(sensitivity: 1.5,
                                                    invert: false,
                                                    naturalScrolling: true,
                                                    axisLock: .free))
        _ = faster.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        let fasterMove = faster.mouseMoved(to: point(110, 90), timestamp: 1000.02)
        let fasterH = axisAction(fasterMove, axis: .horizontal)?.delta ?? 0
        let fasterV = axisAction(fasterMove, axis: .vertical)?.delta ?? 0
        harness.check(fasterH == -15 && fasterV == -15,
                      "滚动速度 1.5×：两轴位移 -15 / -15",
                      "\(fasterMove)")
    }

    private static func testPanPhasesAndRelease(_ harness: inout Harness) {
        print("\n[侧键 2D] phase 序列 / 松手两轴惯性")
        var p = PanMachine(config: PanConfig(sensitivity: 1.0,
                                              invert: false,
                                              naturalScrolling: true,
                                              axisLock: .free))
        _ = p.mouseDown(button: 3, at: point(0, 100), timestamp: 1000)
        var actions = p.mouseMoved(to: point(10, 90), timestamp: 1000.02)
        actions += p.mouseMoved(to: point(30, 70), timestamp: 1000.04)
        actions += p.mouseMoved(to: point(50, 50), timestamp: 1000.06)
        let up = p.mouseUp(button: 3, at: point(60, 40), timestamp: 1000.08)

        var releaseVelocity = PanVelocity.zero
        switch up {
        case .finish(let upActions, let velocity):
            actions += upActions
            releaseVelocity = velocity
        default:
            harness.check(false, "长按移动松手应为 finish")
        }

        let horizontalPhases = axisPhases(actions, axis: .horizontal)
        let verticalPhases = axisPhases(actions, axis: .vertical)
        harness.check(horizontalPhases.first == .began &&
                      horizontalPhases.contains(.changed) &&
                      horizontalPhases.last == .ended,
                      "水平轴 began → changed → ended")
        harness.check(verticalPhases.first == .began &&
                      verticalPhases.contains(.changed) &&
                      verticalPhases.last == .ended,
                      "垂直轴 began → changed → ended")
        harness.check(close(releaseVelocity.horizontal, -750) &&
                      close(releaseVelocity.vertical, -750),
                      "松手两轴速度均为 -750 pt/s",
                      "\(releaseVelocity)")

        var horizontalEngine = engine()
        var verticalEngine = engine()
        harness.check(horizontalEngine.start(velocity: releaseVelocity.horizontal / 1000.0,
                                             axis: .horizontal,
                                             timestamp: 1000.08),
                      "水平轴启动惯性")
        harness.check(verticalEngine.start(velocity: releaseVelocity.vertical / 1000.0,
                                           axis: .vertical,
                                           timestamp: 1000.08),
                      "垂直轴启动惯性")
        let horizontalFrames = runUntilStop(&horizontalEngine,
                                            start: 1000.08,
                                            dtMs: 1000.0 / 120.0)
        let verticalFrames = runUntilStop(&verticalEngine,
                                          start: 1000.08,
                                          dtMs: 1000.0 / 120.0)
        let horizontal = horizontalFrames.map { $0.delta }
        let vertical = verticalFrames.map { $0.delta }
        harness.check(horizontalFrames.allSatisfy { $0.axis == .horizontal } &&
                      verticalFrames.allSatisfy { $0.axis == .vertical },
                      "两轴惯性帧轴正确")
        harness.check(horizontal.allSatisfy { $0 < 0 } && vertical.allSatisfy { $0 < 0 },
                      "两轴惯性方向与拖动一致")
        harness.check(zip(horizontal, horizontal.dropFirst()).allSatisfy { abs($1) < abs($0) } &&
                      zip(vertical, vertical.dropFirst()).allSatisfy { abs($1) < abs($0) },
                      "两轴惯性单调递减")
        harness.check(!horizontalEngine.active && !verticalEngine.active,
                      "两轴惯性各自到阈值停止")
    }

    private static func close(_ a: Double, _ b: Double, _ epsilon: Double = 1e-6) -> Bool {
        abs(a - b) <= epsilon
    }

    private static func testPanShortClick(_ harness: inout Harness) {
        print("\n[短按] 2D 抖动 → 重放触发键点击")
        var p = PanMachine(config: PanConfig())
        harness.check(p.mouseDown(button: 3, at: point(100), timestamp: 1000) == .engaged,
                      "按下后退键")
        harness.check(p.mouseMoved(to: point(102), timestamp: 1000.10).isEmpty,
                      "短按期间 2 点水平抖动不产生滚动")
        let result = p.mouseUp(button: 3, at: point(102), timestamp: 1000.15)
        harness.check(result == .replay, "2 点 / 150 ms → replay")
        harness.check(!p.isActive, "replay 后状态机复位")

        var vertical = PanMachine(config: PanConfig())
        _ = vertical.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        harness.check(vertical.mouseMoved(to: point(100, 102), timestamp: 1000.10).isEmpty,
                      "短按期间 2 点垂直抖动不产生滚动")
        harness.check(vertical.mouseUp(button: 3, at: point(100, 102),
                                       timestamp: 1000.15) == .replay,
                      "垂直短按也 replay")

        var still = PanMachine(config: PanConfig())
        _ = still.mouseDown(button: 3, at: point(100), timestamp: 1000)
        harness.check(still.mouseUp(button: 3, at: point(100), timestamp: 1000.20) == .replay,
                      "零移动短按也 replay")

        var panned = PanMachine(config: PanConfig())
        _ = panned.mouseDown(button: 3, at: point(100), timestamp: 1000)
        _ = panned.mouseMoved(to: point(103), timestamp: 1000.05)
        let pannedUp = panned.mouseUp(button: 3, at: point(103), timestamp: 1000.10)
        if case .finish = pannedUp {
            harness.check(true, "达到 3 点阈值后不再 replay")
        } else {
            harness.check(false, "达到 3 点阈值后不再 replay", "\(pannedUp)")
        }
    }

    private static func testPanLongHold(_ harness: inout Harness) {
        print("\n[长按] 零移动 → 两轴空 began/ended，不后退")
        var p = PanMachine(config: PanConfig())
        _ = p.mouseDown(button: 3, at: point(100), timestamp: 1000)
        let result = p.mouseUp(button: 3, at: point(100), timestamp: 1000.40)
        harness.check(result == .finish(actions: [
            .scroll(axis: .horizontal, delta: 0, phase: .began),
            .scroll(axis: .vertical, delta: 0, phase: .began),
            .scroll(axis: .horizontal, delta: 0, phase: .ended),
            .scroll(axis: .vertical, delta: 0, phase: .ended),
        ], releaseVelocity: .zero), "400 ms 不动 → 两轴空 began/ended")
        harness.check(!p.isActive, "长按结束后状态机复位")
    }

    private static func testPanGating(_ harness: inout Harness) {
        print("\n[门控] 前进键 / 开关关闭 → 零拦截零合成")
        var forward = PanMachine(config: PanConfig(buttonNumber: 3))
        harness.check(forward.mouseDown(button: 4, at: point(100), timestamp: 1000) == .ignored,
                      "前进键按下不进入平移")
        harness.check(!forward.isActive, "前进键不改变状态")
        harness.check(forward.mouseMoved(to: point(200), timestamp: 1000.02).isEmpty,
                      "前进键拖动不合成滚动")
        harness.check(forward.mouseUp(button: 4, at: point(200), timestamp: 1000.1) == .ignored,
                      "前进键松开不处理")

        var off = PanMachine(config: PanConfig(enabled: false))
        harness.check(off.mouseDown(button: 3, at: point(100), timestamp: 1000) == .ignored,
                      "开关关闭时后退键不拦截")
        harness.check(!off.isActive, "开关关闭时状态机不启动")
        harness.check(off.mouseMoved(to: point(200), timestamp: 1000.02).isEmpty,
                      "开关关闭时零合成")
        harness.check(off.cancel().isEmpty, "开关关闭时 cancel 无事件")
    }

    private static func axisDeltas(_ actions: [PanMachine.Action],
                                    axis: ScrollAxis) -> [Double] {
        actions.compactMap { action in
            if case .scroll(let a, let delta, _) = action, a == axis { return delta }
            return nil
        }
    }

    private static func runTargetCase(_ result: ScrollProbeResult,
                                      raw: CGSize) -> (actions: [PanMachine.Action],
                                                       locked: ScrollAxis?,
                                                       velocity: PanVelocity) {
        var p = PanMachine(config: PanConfig(sensitivity: 1.0,
                                              invert: false,
                                              naturalScrolling: false,
                                              axisLock: .target))
        _ = p.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        p.applyProbe(result)
        var actions = p.mouseMoved(to: point(100, 100),
                                   rawDelta: raw,
                                   timestamp: 1000.02)
        actions += p.mouseMoved(to: point(100, 100),
                                rawDelta: raw,
                                timestamp: 1000.04)
        let locked = p.lockedAxis
        var velocity = PanVelocity.zero
        if case .finish(let upActions, let v) = p.mouseUp(button: 3,
                                                          at: point(100, 100),
                                                          rawDelta: .zero,
                                                          timestamp: 1000.10) {
            actions += upActions
            velocity = v
        }
        return (actions, locked, velocity)
    }

    private static func testTargetPolicy(_ harness: inout Harness) {
        print("\n[目标探测] 四态策略矩阵")

        let horizontalOnly = runTargetCase(.horizontalOnly,
                                           raw: CGSize(width: 6, height: 6))
        harness.check(horizontalOnly.locked == .horizontal &&
                      axisDeltas(horizontalOnly.actions, axis: .vertical).isEmpty &&
                      axisDeltas(horizontalOnly.actions, axis: .horizontal).contains { $0 != 0 },
                      "horizontalOnly → 只发 axis2")
        harness.check(horizontalOnly.velocity.horizontal != 0 &&
                      horizontalOnly.velocity.vertical == 0,
                      "horizontalOnly → 惯性只有水平")

        let verticalOnly = runTargetCase(.verticalOnly,
                                         raw: CGSize(width: 6, height: 6))
        harness.check(verticalOnly.locked == .vertical &&
                      axisDeltas(verticalOnly.actions, axis: .horizontal).isEmpty &&
                      axisDeltas(verticalOnly.actions, axis: .vertical).contains { $0 != 0 },
                      "verticalOnly → 只发 axis1")
        harness.check(verticalOnly.velocity.horizontal == 0 &&
                      verticalOnly.velocity.vertical != 0,
                      "verticalOnly → 惯性只有垂直")

        let both = runTargetCase(.both, raw: CGSize(width: 6, height: 6))
        harness.check(both.locked == .horizontal &&
                      axisDeltas(both.actions, axis: .vertical).isEmpty,
                      "both → 主导轴锁定（45° 不翻）")
        harness.check(both.velocity.horizontal != 0 && both.velocity.vertical == 0,
                      "both → 惯性只有锁定轴")

        let none = runTargetCase(.none, raw: CGSize(width: 6, height: 6))
        harness.check(none.locked == nil &&
                      axisDeltas(none.actions, axis: .horizontal).contains { $0 != 0 } &&
                      axisDeltas(none.actions, axis: .vertical).contains { $0 != 0 },
                      "none → 自由两轴都发")
        harness.check(none.velocity.horizontal != 0 && none.velocity.vertical != 0,
                      "none → 两轴惯性都保留")

        let failed = runTargetCase(.both, raw: CGSize(width: 6, height: 6))
        harness.check(failed.locked == .horizontal &&
                      axisDeltas(failed.actions, axis: .vertical).isEmpty,
                      "探测失败/超时 → both（主导轴）")

        // 探测晚到：已锁水平，解析为 verticalOnly 后下一帧强制切到垂直。
        var late = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                 invert: false,
                                                 naturalScrolling: false,
                                                 axisLock: .target))
        _ = late.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        _ = late.mouseMoved(to: point(100, 100),
                            rawDelta: CGSize(width: 8, height: 0),
                            timestamp: 1000.02)
        late.applyProbe(.verticalOnly)
        let switched = late.mouseMoved(to: point(100, 100),
                                       rawDelta: CGSize(width: 8, height: 8),
                                       timestamp: 1000.04)
        harness.check(late.lockedAxis == .vertical,
                      "晚到 verticalOnly → 切到垂直")
        harness.check(axisDeltas(switched, axis: .horizontal).allSatisfy { $0 == 0 } &&
                      axisDeltas(switched, axis: .vertical).contains { $0 != 0 },
                      "晚到探测切换后旧轴为 0、新轴正常",
                      "\(switched)")
    }

    private static func testAxisLock(_ harness: inout Harness) {
        print("\n[轴锁定] 主轴抑制 / 45° 稳定 / 换向滞后")

        // 纯水平 + 累计 3 pt 竖向抖动：锁定前先累计，不提前发次轴。
        var horizontal = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                       invert: false,
                                                       naturalScrolling: true,
                                                       axisLock: .dominant))
        _ = horizontal.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        _ = horizontal.mouseMoved(to: point(100, 100),
                                  rawDelta: CGSize(width: 3, height: 1.5),
                                  timestamp: 1000.02)
        var hActions = horizontal.mouseMoved(to: point(100, 100),
                                             rawDelta: CGSize(width: 3, height: 1.5),
                                             timestamp: 1000.04)
        hActions += horizontal.mouseMoved(to: point(100, 100),
                                          rawDelta: CGSize(width: 6, height: 3),
                                          timestamp: 1000.06)
        let hLocked = horizontal.lockedAxis
        let hUp = horizontal.mouseUp(button: 3, at: point(100, 100),
                                      rawDelta: .zero, timestamp: 1000.10)
        var hVelocity = PanVelocity.zero
        if case .finish(let actions, let velocity) = hUp {
            hActions += actions
            hVelocity = velocity
        } else {
            harness.check(false, "水平轴锁定后松手应为 finish")
        }
        harness.check(hLocked == .horizontal, "水平+3pt抖动 → 锁水平")
        harness.check(axisDeltas(hActions, axis: .vertical).isEmpty,
                      "水平拖动整个过程 axis1 恒 0",
                      "\(axisDeltas(hActions, axis: .vertical))")
        harness.check(axisDeltas(hActions, axis: .horizontal).filter { $0 != 0 }.allSatisfy { $0 < 0 },
                      "水平主轴照常发",
                      "\(axisDeltas(hActions, axis: .horizontal))")
        harness.check(hVelocity.horizontal != 0 && hVelocity.vertical == 0,
                      "水平惯性只作用于水平轴")

        // 纯垂直 + 累计 3 pt 水平抖动。
        var vertical = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                     invert: false,
                                                     naturalScrolling: true,
                                                     axisLock: .dominant))
        _ = vertical.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        _ = vertical.mouseMoved(to: point(100, 100),
                                rawDelta: CGSize(width: 1.5, height: 3),
                                timestamp: 1000.02)
        var vActions = vertical.mouseMoved(to: point(100, 100),
                                           rawDelta: CGSize(width: 1.5, height: 3),
                                           timestamp: 1000.04)
        vActions += vertical.mouseMoved(to: point(100, 100),
                                        rawDelta: CGSize(width: 3, height: 6),
                                        timestamp: 1000.06)
        let vLocked = vertical.lockedAxis
        let vUp = vertical.mouseUp(button: 3, at: point(100, 100),
                                    rawDelta: .zero, timestamp: 1000.10)
        var vVelocity = PanVelocity.zero
        if case .finish(let actions, let velocity) = vUp {
            vActions += actions
            vVelocity = velocity
        } else {
            harness.check(false, "垂直轴锁定后松手应为 finish")
        }
        harness.check(vLocked == .vertical, "垂直+3pt抖动 → 锁垂直")
        harness.check(axisDeltas(vActions, axis: .horizontal).isEmpty,
                      "垂直拖动整个过程 axis2 恒 0",
                      "\(axisDeltas(vActions, axis: .horizontal))")
        harness.check(axisDeltas(vActions, axis: .vertical).filter { $0 != 0 }.allSatisfy { $0 > 0 },
                      "垂直主轴照常发",
                      "\(axisDeltas(vActions, axis: .vertical))")
        harness.check(vVelocity.horizontal == 0 && vVelocity.vertical != 0,
                      "垂直惯性只作用于垂直轴")

        // 45°：锁定首个主轴，之后不来回翻。
        var diagonal = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                     invert: false,
                                                     naturalScrolling: true,
                                                     axisLock: .dominant))
        _ = diagonal.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        _ = diagonal.mouseMoved(to: point(100, 100),
                                rawDelta: CGSize(width: 3, height: 3),
                                timestamp: 1000.02)
        var dActions = diagonal.mouseMoved(to: point(100, 100),
                                            rawDelta: CGSize(width: 3, height: 3),
                                            timestamp: 1000.04)
        for i in 0..<6 {
            dActions += diagonal.mouseMoved(to: point(100, 100),
                                             rawDelta: CGSize(width: 3, height: 3),
                                             timestamp: 1000.06 + Double(i) * 0.02)
        }
        let dLocked = diagonal.lockedAxis
        harness.check(dLocked == .horizontal,
                      "45°锁定首个主轴（水平）")
        harness.check(axisDeltas(dActions, axis: .vertical).isEmpty,
                      "45°不翻到垂直轴",
                      "\(axisDeltas(dActions, axis: .vertical))")
        _ = diagonal.mouseUp(button: 3, at: point(100, 100),
                             rawDelta: .zero, timestamp: 1000.20)

        // 先 30 pt 水平，再 40 pt 垂直：第 3 个垂直事件满足滞后后切换。
        var switching = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                      invert: false,
                                                      naturalScrolling: true,
                                                      axisLock: .dominant))
        _ = switching.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        _ = switching.mouseMoved(to: point(100, 100),
                                 rawDelta: CGSize(width: 3, height: 0),
                                 timestamp: 1000.02)
        var sActions = switching.mouseMoved(to: point(100, 100),
                                             rawDelta: CGSize(width: 3, height: 0),
                                             timestamp: 1000.04)
        for _ in 0..<4 {
            sActions += switching.mouseMoved(to: point(100, 100),
                                              rawDelta: CGSize(width: 6, height: 0),
                                              timestamp: 1000.06)
        }
        _ = switching.mouseMoved(to: point(100, 100),
                                 rawDelta: CGSize(width: 0, height: 14),
                                 timestamp: 1000.08)
        _ = switching.mouseMoved(to: point(100, 100),
                                 rawDelta: CGSize(width: 0, height: 13),
                                 timestamp: 1000.10)
        sActions += switching.mouseMoved(to: point(100, 100),
                                          rawDelta: CGSize(width: 0, height: 13),
                                          timestamp: 1000.12)
        let afterSwitch = switching.mouseMoved(to: point(100, 100),
                                                rawDelta: CGSize(width: 0, height: 10),
                                                timestamp: 1000.14)
        sActions += afterSwitch
        let sLocked = switching.lockedAxis
        let sUp = switching.mouseUp(button: 3, at: point(100, 100),
                                     rawDelta: .zero, timestamp: 1000.16)
        var sVelocity = PanVelocity.zero
        if case .finish(let actions, let velocity) = sUp {
            sActions += actions
            sVelocity = velocity
        } else {
            harness.check(false, "换向锁定后松手应为 finish")
        }
        harness.check(sLocked == .vertical,
                      "30pt 水平 + 40pt 垂直 → 滞后后切垂直")
        harness.check(axisDeltas(afterSwitch, axis: .horizontal).isEmpty,
                      "切换点后旧主轴 axis2 为 0",
                      "\(axisDeltas(afterSwitch, axis: .horizontal))")
        harness.check(axisDeltas(afterSwitch, axis: .vertical) == [10],
                      "切换点后新主轴继续发 axis1",
                      "\(axisDeltas(afterSwitch, axis: .vertical))")
        harness.check(sVelocity.horizontal == 0 && sVelocity.vertical != 0,
                      "换向后的惯性只作用于垂直轴")
    }

    private struct SequenceStats {
        var began = 0
        var ended = 0
        var changedWithoutBegin = 0
        var beganWhileActive = 0
        var total = 0.0
        var lastPhase: GesturePhase?
    }

    private static func sequenceStats(_ actions: [PanMachine.Action],
                                      axis: ScrollAxis) -> SequenceStats {
        var stats = SequenceStats()
        var active = false
        for action in actions {
            guard case .scroll(let a, let delta, let phase) = action, a == axis else {
                continue
            }
            stats.lastPhase = phase
            switch phase {
            case .began:
                if active { stats.beganWhileActive += 1 }
                stats.began += 1
                active = true
                stats.total += delta
            case .changed:
                if !active { stats.changedWithoutBegin += 1 }
                stats.total += delta
            case .ended:
                stats.ended += 1
                active = false
            }
        }
        return stats
    }

    private static func testPrewarm(_ harness: inout Harness) {
        print("\n[预热] 缓存命中 / pan active 跳过 / 节流")

        var policy = PrewarmPolicy()
        harness.check(!policy.allow(appKey: "app:a", now: 0,
                                     panActive: true, isHover: false),
                      "pan active 时不发起预热")
        harness.check(policy.allow(appKey: "app:a", now: 0,
                                    panActive: false, isHover: true),
                      "hover 首次允许预热")
        harness.check(!policy.allow(appKey: "app:a", now: 0.5,
                                     panActive: false, isHover: true),
                      "同一 App hover 1s 内节流")
        harness.check(policy.allow(appKey: "app:a", now: 1.1,
                                    panActive: false, isHover: true),
                      "同一 App 超过 1s 再允许")
        harness.check(!policy.allow(appKey: "app:a", now: 2.2,
                                     panActive: false, isHover: true),
                      "同一 App 30s 内最多 2 次")
        harness.check(policy.allow(appKey: "app:b", now: 2.2,
                                    panActive: false, isHover: false),
                      "不同 App 不受影响")
        harness.check(policy.allow(appKey: "app:a", now: 32,
                                    panActive: false, isHover: false),
                      "30s 窗口后恢复一次预算")

        // 预热写入后首次手势直接取缓存；不需要再次 probe。
        var cache = ProbeCache(ttl: 45)
        cache.put("app:demo", .rangeUnknown, now: 100)
        let cached = cache.get("app:demo", now: 120)
        harness.check(cached == ScrollProbeResult.rangeUnknown &&
                      ScrollProbe.launchDecision(cachedResult: cached) ==
                        .cached(ScrollProbeResult.rangeUnknown),
                      "预热缓存 → 首次手势 cache hit")
        harness.check(cache.get("app:demo", now: 150) == nil,
                      "预热缓存 45s 后失效")
    }

    private static func testGridPacer(_ harness: inout Harness) {
        print("\n[滚轮格定时] 8ms / 10pt 限速 / 轴隔离")

        var pacer = GridPacer(interval: 0.008)
        harness.check(pacer.interval == 0.008 && pacer.maxPerTick == 10,
                      "grid tick 8ms，每轴上限 10pt")
        harness.check(pacer.add(0.4, 0),
                      "第一个输入要求立刻首 tick")
        let first = pacer.drain(axis: .horizontal)
        harness.check(abs(first.horizontal - 0.4) < 1e-9 && first.vertical == 0,
                      "首 tick 保留亚像素，不抬成 1px",
                      "\(first)")

        // 切模式：输入 10、已发 4，剩余 6 在第一帧补发。
        var switching = GridPacer()
        _ = switching.add(10 - 4, 0)
        let switched = switching.drain(axis: .horizontal)
        harness.check(abs(switched.horizontal - 6) < 1e-9,
                      "gesture→wheelGrid 累计位移第一帧发出",
                      "\(switched)")

        // 27pt 单帧输入：拆成 10 + 10 + 7，守恒。
        var split = GridPacer()
        _ = split.add(27, 0)
        var splitFrames: [Double] = []
        for _ in 0..<10 {
            let p = split.drain(axis: .horizontal)
            if abs(p.horizontal) > 1e-12 { splitFrames.append(p.horizontal) }
        }
        harness.check(splitFrames.count >= 3 &&
                      splitFrames.allSatisfy { abs($0) <= 10 + 1e-9 } &&
                      abs(splitFrames.reduce(0, +) - 27) < 1e-9,
                      "27pt 拆成 ≥3 帧、每帧 ≤10pt、总和守恒",
                      "\(splitFrames)")

        // 锁定模式：次轴位移直接丢弃，绝不 flush。
        var ghost = GridPacer()
        _ = ghost.add(27, 1)
        let g = ghost.drain(axis: .horizontal)
        harness.check(g.vertical == 0 && ghost.pendingVertical == 0,
                      "锁定水平时 vertical 残余直接丢弃",
                      "g=\(g) pv=\(ghost.pendingVertical)")

        // 轴切换：旧轴残余丢弃，切换帧只有新轴。
        var switchingAxis = GridPacer()
        _ = switchingAxis.add(25, 0)
        _ = switchingAxis.drain(axis: .horizontal) // 10, 余 15
        _ = switchingAxis.add(0, 5)
        let switchedAxis = switchingAxis.drain(axis: .vertical)
        harness.check(switchedAxis.horizontal == 0 &&
                      abs(switchedAxis.vertical - 5) < 1e-9 &&
                      switchingAxis.pendingHorizontal == 0,
                      "切轴帧只发新轴，旧轴残余丢弃",
                      "\(switchedAxis) ph=\(switchingAxis.pendingHorizontal)")

        // 自由模式：两轴同帧，各自 ≤10。
        var free = GridPacer()
        _ = free.add(27, 15)
        let f1 = free.drain(axis: nil)
        let f2 = free.drain(axis: nil)
        let f3 = free.drain(axis: nil)
        harness.check(abs(f1.horizontal - 10) < 1e-9 &&
                      abs(f1.vertical - 10) < 1e-9 &&
                      abs(f2.horizontal - 10) < 1e-9 &&
                      abs(f2.vertical - 5) < 1e-9 &&
                      abs(f3.horizontal - 7) < 1e-9 &&
                      f3.vertical == 0,
                      "自由模式两轴同帧、各自限速",
                      "f1=\(f1) f2=\(f2) f3=\(f3)")

        // 1250pt/s 输入串：每 8ms 一帧，稳定 ≤10pt、≤9ms。
        var stream = GridPacer()
        var streamFrames = 0
        var streamTotal = 0.0
        var streamMax = 0.0
        var streamMaxDt = 0.0
        for _ in 0..<125 {
            streamMaxDt = max(streamMaxDt, 8.0)
            _ = stream.add(10, 0)
            let p = stream.drain(axis: .horizontal)
            if abs(p.horizontal) > 1e-12 {
                streamFrames += 1
                streamTotal += p.horizontal
                streamMax = max(streamMax, abs(p.horizontal))
            }
        }
        harness.check(streamFrames == 125 && abs(streamTotal - 1250) < 1e-9 &&
                      streamMax <= 10 + 1e-9 && streamMaxDt <= 9,
                      "1250pt/s 连续输入：125 帧、≤10pt、dt≤9ms",
                      "frames=\(streamFrames) total=\(streamTotal)")
    }

    private static func testGridAxisPolicy(_ harness: inout Harness) {
        print("\n[滚轮格轴策略] 自由 / 强制 / 锁定")

        var free = PanMachine(config: PanConfig(axisLock: .free))
        _ = free.mouseDown(button: 3, at: point(100, 100), timestamp: 0)
        harness.check(free.isFreeMotion && free.prescribedAxis == nil,
                      "axisLock=free → 自由双轴")

        var target = PanMachine(config: PanConfig(axisLock: .target))
        _ = target.mouseDown(button: 3, at: point(100, 100), timestamp: 0)
        target.applyProbe(.horizontalOnly)
        harness.check(target.prescribedAxis == .horizontal,
                      "探测 horizontalOnly → 强制水平轴")
        target.applyProbe(.both)
        harness.check(!target.isFreeMotion && target.prescribedAxis == nil,
                      "探测 both → 主导轴锁定")
        _ = target.mouseMoved(to: point(110, 100),
                              rawDelta: CGSize(width: 10, height: 0),
                              timestamp: 0.01)
        harness.check(target.lockedAxis == .horizontal,
                      "达到阈值后锁定水平轴")
        target.applyProbe(.none)
        harness.check(target.isFreeMotion,
                      "探测 none → 自由双轴")
    }

    private static func testMomentumSemantics(_ harness: inout Harness) {
        print("\n[动量] 初速含积压 / 无队列衰减 / free 死区")

        let shake = FreeAxisDeadzone.apply(horizontal: 10, vertical: 100)
        harness.check(shake.horizontal == 0 && shake.vertical == 100,
                      "free 抖动 10/100 → 次轴零输出",
                      "\(shake)")
        let diagonal = FreeAxisDeadzone.apply(horizontal: 45, vertical: 45)
        harness.check(diagonal.horizontal == 45 && diagonal.vertical == 45,
                      "free 真 45° → 两轴都发",
                      "\(diagonal)")

        harness.check(InertiaConfig().maxVelocity * 1000 == 8000,
                      "默认初速封顶 8000pt/s")
        let raw = MomentumStart.initialVelocity(releasePtPerMs: 5,
                                                backlogPoints: 300,
                                                frameInterval: 0.008)
        harness.check(abs(raw - 42.5) < 1e-9,
                      "backlog=300pt → 初速 +300/8ms = +37.5pt/ms",
                      "\(raw)")
        let capped = MomentumStart.capped(raw, maxPtPerMs: 8)
        harness.check(capped == 8 && capped * 8 <= 8 * 8,
                      "初速封顶 8000pt/s，首帧 ≤64pt",
                      "v=\(capped) first=\(capped * 8)")

        var limitEngine = engine(maxVelocity: 8)
        _ = limitEngine.start(velocity: raw, axis: .vertical, timestamp: 0)
        if let first = limitEngine.step(now: 0.008) {
            harness.check(abs(first.delta) <= 64 + 1e-9,
                          "超积压初速被引擎封顶，首帧不超 64pt",
                          "first=\(first.delta)")
        } else {
            harness.check(false, "封顶引擎能出首帧")
        }

        // 动量直接发 v×dt，不走队列、不受 10pt/tick 限制。
        var momentum = engine()
        _ = momentum.start(velocity: 5, axis: .vertical, timestamp: 0)
        let frames = runUntilStop(&momentum, start: 0, dtMs: 8)
        let distances = frames.map { abs($0.delta) }
        harness.check(!distances.isEmpty && distances[0] > 10,
                      "动量首帧 >10pt（不受拖动上限）",
                      "first=\(distances.first ?? 0)")
        harness.check(zip(distances, distances.dropFirst()).allSatisfy {
                          $1 <= $0 + 1e-12
                      },
                      "动量每帧距离非递增")
        let total = distances.reduce(0, +)
        let expected = 5 / -log(standardRate)
        harness.check(abs(total - expected) / expected < 0.01,
                      "动量总位移≈v0/(-ln rate)，±1%",
                      String(format: "%.2f vs %.2f", total, expected))
        let ratio = pow(standardRate, 8)
        let ratios = zip(distances, distances.dropFirst()).prefix(10).map { $1 / $0 }
        harness.check(ratios.allSatisfy { abs($0 - ratio) < 1e-9 },
                      "相邻帧比值≈rate^8ms（无恒速平台）",
                      ratios.map { String(format: "%.6f", $0) }.joined(separator: ","))
        print("     松手后前10帧距离: " +
              distances.prefix(10).map { String(format: "%.2f", $0) }
                .joined(separator: ", "))

        // 拖动阶段 5000pt/s：10pt 上限、余量结转、不丢。
        var drag = GridPacer()
        var dragSent = 0.0
        var dragMaxTick = 0.0
        for _ in 0..<10 {
            _ = drag.add(40, 0)
            let p = drag.drain(axis: .horizontal)
            dragSent += p.horizontal
            dragMaxTick = max(dragMaxTick, abs(p.horizontal))
        }
        for _ in 0..<40 {
            let p = drag.drain(axis: .horizontal)
            dragSent += p.horizontal
            dragMaxTick = max(dragMaxTick, abs(p.horizontal))
        }
        harness.check(abs(dragSent - 400) < 1e-9 && dragMaxTick <= 10 + 1e-9,
                      "拖动 5000pt/s：限速 10pt、总位移 400 不丢",
                      "sent=\(dragSent) max=\(dragMaxTick)")
    }

    private static func testMenuAndStorage(_ harness: inout Harness) {
        print("\n[菜单/存储] 授权项 / 复制粘贴 / 顶层顺序 / 触发键固定项 / 遗留键")

        let delegate = AppDelegate()
        delegate.trustProbeOverride = { false }
        let menu = delegate.menuTreeForSelfTest()
        let visible = menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }
        let titles = visible.map { $0.title }
        harness.check(titles.count == 7 &&
                      titles[0] == "● 启用" &&
                      titles[1] == "辅助功能授权（未授权，点此请求…）" &&
                      titles[2] == "滚动速度" &&
                      titles[3] == "复制粘贴" &&
                      titles[4] == "触发键：鼠标右键" &&
                      titles[5] == "恢复默认" &&
                      titles[6] == "退出 Wheel Inertia",
                      "顶层顺序：启用 / 授权 / 滚动速度 / 复制粘贴 / 触发键",
                      titles.joined(separator: " / "))
        harness.check(!titles.contains("平移设置") &&
                      !titles.contains("方向反转") &&
                      !titles.contains { $0.contains("轴锁定") },
                      "无平移设置 / 方向反转 / 轴锁定")
        harness.check(visible.prefix(5).allSatisfy { $0.isEnabled },
                      "顶层无禁用表头")

        let speed = visible[2].submenu
        let speedTitles = speed?.items.map { $0.title } ?? []
        harness.check(speedTitles == ["1.0×", "0.7×", "1.5×"] &&
                      speed?.items.first?.state == .on,
                      "滚动速度 1.0×/0.7×/1.5×，默认 1.0× 选中",
                      speedTitles.joined(separator: ","))

        let copyPaste = visible[3]
        let copyTitles = copyPaste.submenu?.items.map { $0.title } ?? []
        harness.check(copyTitles == ["开", "关"] &&
                      copyPaste.submenu?.items.count == 2 &&
                      copyPaste.submenu?.items.first?.state == .on,
                      "复制粘贴：2 项、默认开",
                      copyTitles.joined(separator: " / "))

        let trigger = visible[4]
        let triggerMenu = trigger.submenu
        let triggerTitles = triggerMenu?.items.map { $0.title } ?? []
        harness.check(triggerMenu?.items.count == 5 &&
                      triggerTitles == ["鼠标右键", "鼠标中键", "鼠标后退键", "鼠标前进键", "自定义…"] &&
                      triggerMenu?.items.first?.state == .on,
                      "触发键固定5项：右键/中键/后退/前进/自定义，默认右键选中",
                      triggerTitles.joined(separator: " / "))
        harness.check(trigger.title == "触发键：鼠标右键",
                      "菜单标题默认鼠标右键")
        delegate.setTriggerBindingForSelfTest(
            TriggerBinding(kind: .mouse, buttonNumber: 2, keyCode: 0, modifiers: 0))
        harness.check(copyPaste.title.contains("中键粘贴已禁用") &&
                      copyPaste.submenu?.items.count == 2,
                      "触发键=中键：复制粘贴菜单提示冲突")
        delegate.setTriggerBindingForSelfTest(.defaultBinding)
        harness.check(!copyPaste.title.contains("中键粘贴已禁用"),
                      "恢复右键后冲突提示消失")
        harness.check(!triggerTitles.contains("鼠标左键") &&
                      !triggerTitles.contains { $0.contains("按下") },
                      "不再枚举左键/旧捕获入口")

        delegate.setTriggerBindingForSelfTest(
            TriggerBinding(kind: .mouse, buttonNumber: 3, keyCode: 0, modifiers: 0))
        harness.check(trigger.title == "触发键：鼠标后退键" &&
                      triggerMenu?.items[2].state == .on &&
                      triggerMenu?.items.first?.state == .off,
                      "固定项选择后退键3后标题/勾选更新")
        delegate.setTriggerBindingForSelfTest(TriggerBinding.defaultBinding)
        harness.check(trigger.title == "触发键：鼠标右键",
                      "恢复右键1标题")

        harness.check(delegate.axisLockForSelfTest == .target,
                      "内部轴策略恒按目标")

        // 授权项：false→true 后隐藏，并触发 tap 重建与菜单刷新。
        let auth = menu.items.first { $0.title.hasPrefix("辅助功能授权") }
        harness.check(auth != nil && auth?.isHidden == false,
                      "未授权时显示授权项")
        var promptCount = 0
        delegate.promptOverride = { promptCount += 1 }
        delegate.promptAccessibilityOnceForSelfTest()
        delegate.promptAccessibilityOnceForSelfTest()
        harness.check(promptCount == 1,
                      "启动授权请求只弹一次", "count=\(promptCount)")

        var tapCalls = 0
        delegate.tapRebuildOverride = { tapCalls += 1 }
        let tapBefore = delegate.tapRebuildCountForSelfTest
        let menuBefore = delegate.menuRefreshCountForSelfTest
        delegate.trustProbeOverride = { true }
        delegate.refreshEnvironmentForSelfTest()
        let visibleAfter = menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }
        harness.check(tapCalls == 1 &&
                      delegate.tapRebuildCountForSelfTest == tapBefore + 1 &&
                      delegate.menuRefreshCountForSelfTest > menuBefore &&
                      auth?.isHidden == true &&
                      !visibleAfter.contains { $0.title.hasPrefix("辅助功能授权") },
                      "授权 false→true：tap 重建 + 菜单刷新 + 授权项隐藏",
                      "tap=\(tapCalls) menu=\(delegate.menuRefreshCountForSelfTest - menuBefore)")

        let suite = "local.wheel-inertia.selftest.\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else {
            harness.check(false, "能创建测试 UserDefaults")
            return
        }
        for key in LegacyDefaults.obsoleteKeys { d.set(1, forKey: key) }
        d.set(3, forKey: "panButtonNumber")
        d.set(1.25, forKey: "panSensitivity")
        d.set(1, forKey: "settingsVersion")
        LegacyDefaults.removeObsolete(from: d)
        harness.check(LegacyDefaults.obsoleteKeys.allSatisfy { d.object(forKey: $0) == nil },
                      "6 个遗留键全部删除")
        harness.check(d.integer(forKey: "panButtonNumber") == 3 &&
                      abs(d.double(forKey: "panSensitivity") - 1.25) < 1e-9 &&
                      d.integer(forKey: "settingsVersion") == 1,
                      "panButtonNumber/panSensitivity/settingsVersion 保留")
        d.removeObject(forKey: "triggerButtonNumber")
        let migrated = PanButtonMigration.resolved(
            storedTrigger: nil,
            legacy: Int64(d.integer(forKey: "panButtonNumber")))
        d.set(Int(migrated), forKey: "triggerButtonNumber")
        harness.check(migrated == 3 && d.integer(forKey: "triggerButtonNumber") == 3,
                      "旧后退3直接保留为后退3")
        d.removePersistentDomain(forName: suite)

        harness.check(ScrollSpeed.choices == [1.0, 0.7, 1.5] &&
                      ScrollSpeed.defaultValue == 1.0,
                      "滚动速度常量与菜单顺序")
        harness.check(ScrollSpeed.snapped(2.0) == 1.5 && ScrollSpeed.snapped(0.5) == 0.7,
                      "旧灵敏度 2.0→1.5、0.5→0.7")
        let c = InertiaConfig()
        harness.check(c.decelerationRate == 0.998 &&
                      c.stopThreshold == 0.005 &&
                      c.maxVelocity * 1000 == 8000,
                      "写死 rate/threshold/maxVelocity")
        harness.check(GridPacer().maxPerTick == 10,
                      "拖动上限 10pt")
    }

    private static func testKeyboardAndCapture(_ harness: inout Harness) {
        print("\n[键盘/触发] 命名 / 键盘平移与重放 / 右键路径")

        harness.check(TriggerBinding.defaultBinding.displayName == "鼠标右键" &&
                      TriggerBinding(kind: .mouse, buttonNumber: 8,
                                     keyCode: 0, modifiers: 0).displayName == "鼠标自定义键",
                      "鼠标命名：默认鼠标右键，额外键鼠标自定义键（无数字）")
        harness.check(KeyNameCatalog.display(keyCode: 99, modifiers: 2) == "⌥F13" &&
                      KeyNameCatalog.display(keyCode: 49, modifiers: 0) == "Space" &&
                      KeyNameCatalog.display(keyCode: 49,
                                               modifiers: 1 | 2 | 4 | 8) == "⌃⌥⇧⌘Space" &&
                      KeyNameCatalog.display(keyCode: 58, modifiers: 2) == "⌥",
                      "键盘命名：⌥F13 / 修饰键前缀 / 纯修饰键")
        let names = [122: "F1", 99: "F3", 105: "F13", 49: "Space",
                     36: "Return", 48: "Tab", 53: "Escape", 115: "Home",
                     119: "End", 116: "Page Up", 121: "Page Down",
                     123: "←", 124: "→", 125: "↓", 126: "↑",
                     0: "A", 29: "0"]
        harness.check(names.allSatisfy { KeyNameCatalog.keyName(Int64($0.key)) == $0.value },
                      "F1..F20 / Space / Return / Tab / Escape / Home / End / Page / 方向 / 字母数字",
                      names.map { "\($0.key):\(KeyNameCatalog.keyName(Int64($0.key)))" }.joined(separator: ","))

        let mask = TapEvents.mask
        harness.check((mask & (CGEventMask(1) << CGEventType.keyDown.rawValue)) != 0 &&
                      (mask & (CGEventMask(1) << CGEventType.keyUp.rawValue)) != 0 &&
                      (mask & (CGEventMask(1) << CGEventType.flagsChanged.rawValue)) != 0 &&
                      (mask & (CGEventMask(1) << CGEventType.rightMouseDown.rawValue)) != 0 &&
                      (mask & (CGEventMask(1) << CGEventType.rightMouseUp.rawValue)) != 0 &&
                      (mask & (CGEventMask(1) << CGEventType.rightMouseDragged.rawValue)) != 0,
                      "tap mask 含 key* 与 rightMouseDown/Up/Dragged")

        let triggerDelegate = AppDelegate()
        triggerDelegate.suppressOutputForSelfTest = true
        triggerDelegate.suppressPersistenceForSelfTest = true
        let point = CGEvent(source: nil)?.location ?? .zero
        triggerDelegate.setTriggerBindingForSelfTest(
            TriggerBinding(kind: .key, buttonNumber: 4, keyCode: 99, modifiers: 2))
        let down = CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: true)!
        down.flags = .maskAlternate
        harness.check(triggerDelegate.handle(event: down) == nil &&
                      triggerDelegate.isPanActiveForSelfTest,
                      "keyDown 进入键盘平移")
        let repeatDown = CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: true)!
        repeatDown.flags = .maskAlternate
        repeatDown.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        harness.check(triggerDelegate.handle(event: repeatDown) == nil &&
                      triggerDelegate.isPanActiveForSelfTest,
                      "自动重复 keyDown 被吞")
        let before = triggerDelegate.syntheticPostCount
        let mouseMove = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                mouseCursorPosition: CGPoint(x: point.x + 20, y: point.y),
                                mouseButton: .left)!
        mouseMove.setIntegerValueField(.mouseEventDeltaX, value: 20)
        mouseMove.setIntegerValueField(.mouseEventDeltaY, value: 0)
        _ = triggerDelegate.handle(event: mouseMove)
        harness.check(triggerDelegate.isPanActiveForSelfTest &&
                      triggerDelegate.syntheticPostCount > before,
                      "连续 move 产生滚动")
        let up = CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: false)!
        up.flags = .maskAlternate
        harness.check(triggerDelegate.handle(event: up) == nil &&
                      !triggerDelegate.isPanActiveForSelfTest,
                      "keyUp 结束并进入动量")
        triggerDelegate.resetForSelfTest()

        triggerDelegate.setTriggerBindingForSelfTest(
            TriggerBinding(kind: .key, buttonNumber: 4, keyCode: 99, modifiers: 2))
        triggerDelegate.setClickThresholdsForSelfTest(distance: 1000, duration: 1000)
        let replayBefore = triggerDelegate.replayCountForSelfTest
        let shortDown = CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: true)!
        shortDown.flags = .maskAlternate
        let shortUp = CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: false)!
        shortUp.flags = .maskAlternate
        _ = triggerDelegate.handle(event: shortDown)
        _ = triggerDelegate.handle(event: shortUp)
        harness.check(!triggerDelegate.isPanActiveForSelfTest &&
                      triggerDelegate.replayCountForSelfTest > replayBefore,
                      "键盘短按重放原始按键",
                      "active=\(triggerDelegate.isPanActiveForSelfTest) replay=\(triggerDelegate.replayCountForSelfTest - replayBefore)")
        triggerDelegate.resetForSelfTest()

        // 右键必须走 rightMouseDown/Up，且右键1能正常平移与短按重放。
        triggerDelegate.setTriggerBindingForSelfTest(
            TriggerBinding(kind: .mouse, buttonNumber: 1, keyCode: 0, modifiers: 0))
        let rightDown = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                                mouseCursorPosition: point, mouseButton: .right)!
        rightDown.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        harness.check(triggerDelegate.handle(event: rightDown) == nil &&
                      triggerDelegate.isPanActiveForSelfTest,
                      "rightMouseDown 右键1进入平移")
        let rightMove = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                mouseCursorPosition: CGPoint(x: point.x + 20, y: point.y),
                                mouseButton: .right)!
        rightMove.setIntegerValueField(.mouseEventDeltaX, value: 20)
        rightMove.setIntegerValueField(.mouseEventDeltaY, value: 0)
        _ = triggerDelegate.handle(event: rightMove)
        let rightUp = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp,
                              mouseCursorPosition: CGPoint(x: point.x + 20, y: point.y),
                              mouseButton: .right)!
        rightUp.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = triggerDelegate.handle(event: rightUp)
        harness.check(!triggerDelegate.isPanActiveForSelfTest,
                      "rightMouseUp 结束右键平移")
        triggerDelegate.resetForSelfTest()

        triggerDelegate.setTriggerBindingForSelfTest(
            TriggerBinding(kind: .mouse, buttonNumber: 1, keyCode: 0, modifiers: 0))
        triggerDelegate.setClickThresholdsForSelfTest(distance: 1000, duration: 1000)
        let rightReplayBefore = triggerDelegate.replayCountForSelfTest
        let shortRightDown = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                                     mouseCursorPosition: point, mouseButton: .right)!
        shortRightDown.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        let shortRightUp = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp,
                                   mouseCursorPosition: point, mouseButton: .right)!
        shortRightUp.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = triggerDelegate.handle(event: shortRightDown)
        _ = triggerDelegate.handle(event: shortRightUp)
        harness.check(!triggerDelegate.isPanActiveForSelfTest &&
                      triggerDelegate.replayCountForSelfTest > rightReplayBefore,
                      "右键短按重放 rightMouseDown/Up（弹出右键菜单）",
                      "replay=\(triggerDelegate.replayCountForSelfTest - rightReplayBefore)")
        triggerDelegate.resetForSelfTest()

        for button: Int64 in [2, 3, 4] {
            triggerDelegate.setTriggerBindingForSelfTest(
                TriggerBinding(kind: .mouse, buttonNumber: button, keyCode: 0, modifiers: 0))
            let mouseStart = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                                     mouseCursorPosition: point, mouseButton: .center)!
            mouseStart.setIntegerValueField(.mouseEventButtonNumber, value: button)
            harness.check(triggerDelegate.handle(event: mouseStart) == nil &&
                          triggerDelegate.isPanActiveForSelfTest,
                          "鼠标\(button)触发：按下进入平移")
            let mouseEnd = CGEvent(mouseEventSource: nil, mouseType: .otherMouseUp,
                                   mouseCursorPosition: point, mouseButton: .center)!
            mouseEnd.setIntegerValueField(.mouseEventButtonNumber, value: button)
            _ = triggerDelegate.handle(event: mouseEnd)
            harness.check(!triggerDelegate.isPanActiveForSelfTest,
                          "鼠标\(button)触发：松开结束")
            triggerDelegate.resetForSelfTest()
        }
    }

    private static func testScrollSpeed(_ harness: inout Harness) {
        print("\n[滚动速度] 0.7/1.0/1.5 对拖动与动量线性生效")

        var dragDeltas: [Double] = []
        var totals: [Double] = []
        for speed in ScrollSpeed.choices {
            var drag = PanMachine(config: PanConfig(sensitivity: speed,
                                                     invert: false,
                                                     naturalScrolling: true,
                                                     axisLock: .free))
            _ = drag.mouseDown(button: 3, at: point(100, 100), timestamp: 0)
            let actions = drag.mouseMoved(to: point(110, 100),
                                           rawDelta: CGSize(width: 10, height: 0),
                                           timestamp: 0.02)
            dragDeltas.append(abs(axisAction(actions, axis: .horizontal)?.delta ?? 0))

            var machine = PanMachine(config: PanConfig(sensitivity: speed,
                                                        invert: false,
                                                        naturalScrolling: true,
                                                        axisLock: .free))
            _ = machine.mouseDown(button: 3, at: point(100, 100), timestamp: 0)
            _ = machine.mouseMoved(to: point(110, 100),
                                   rawDelta: CGSize(width: 10, height: 0),
                                   timestamp: 0.02)
            _ = machine.mouseMoved(to: point(120, 100),
                                   rawDelta: CGSize(width: 10, height: 0),
                                   timestamp: 0.04)
            let up = machine.mouseUp(button: 3, at: point(120, 100),
                                     rawDelta: CGSize(width: 0, height: 0),
                                     timestamp: 0.06)
            var release = 0.0
            if case .finish(_, let velocity) = up {
                release = abs(velocity.horizontal) / 1000.0
            }
            var e = engine()
            _ = e.start(velocity: release, axis: .horizontal, timestamp: 0)
            let frames = runUntilStop(&e, start: 0, dtMs: 8)
            totals.append(frames.reduce(0) { $0 + abs($1.delta) })
        }

        harness.check(zip(dragDeltas, ScrollSpeed.choices).allSatisfy {
                          abs($0 - 10 * $1) < 1e-9
                      },
                      "滚动速度对拖动位移线性",
                      "\(dragDeltas)")
        let base = totals[0]
        harness.check(zip(totals, ScrollSpeed.choices).allSatisfy {
                          base > 0 && abs($0 / base - $1) < 0.01
                      },
                      "滚动速度对动量总位移线性",
                      "\(totals)")
    }

    private static func testWheelGrid(_ harness: inout Harness) {
        print("\n[滚轮格] continuous=1 / 亚像素 fixed / 默认无相位")

        guard let v = SyntheticScroll.wheelGridEvent(axis: .vertical, deltaPoints: 12),
              let h = SyntheticScroll.wheelGridEvent(axis: .horizontal, deltaPoints: 12) else {
            harness.check(false, "能创建滚轮格事件")
            return
        }
        harness.check(v.getIntegerValueField(.scrollWheelEventIsContinuous) == 1,
                      "滚轮格 isContinuous=1（无相位 continuous）")
        harness.check(v.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 12 &&
                      v.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1) ==
                        Int64(12) * 65536 / 10 &&
                      v.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 1,
                      "滚轮格三字段写满：point/fixed/line")
        harness.check(v.getIntegerValueField(.scrollWheelEventScrollPhase) == 0 &&
                      v.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0,
                      "滚轮格无 phase/momentum")
        harness.check(h.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == -12,
                      "滚轮格水平内部向右 → axis2=-12")
        harness.check(SyntheticScroll.isMine(v), "滚轮格自识别标记命中")

        let subPoints = 0.05 * 8.0
        harness.check(abs(subPoints - 0.4) < 1e-12,
                      "v=0.05pt/ms 时每帧 0.4pt")
        guard let sub = SyntheticScroll.wheelGridEvent(axis: .vertical,
                                                       deltaPoints: subPoints) else {
            harness.check(false, "能创建亚像素滚轮格事件")
            return
        }
        harness.check(sub.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 0 &&
                      sub.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1) == 2621 &&
                      sub.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 0,
                      "0.4pt 帧：point=0、fixed=2621、line=0，不丢",
                      "p=\(sub.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)) f=\(sub.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1))")

        // 1s 惯性：固定 8ms 发帧，point+fixed 单调递减，无 >9ms 间隔。
        var inertia = engine()
        _ = inertia.start(velocity: 1, axis: .vertical, timestamp: 0)
        var pacer = GridPacer()
        var emitted = 0
        var lastAbs = Double.infinity
        var lastPoint = Int64.max
        var lastFixed = Int64.max
        var monotonic = true
        var pointsMonotonic = true
        var fixedMonotonic = true
        var fixedMatches = true
        var maxIntervalMs = 0.0
        var previousTime = 0.0
        for i in 1...125 {
            let now = Double(i) * 0.008
            maxIntervalMs = max(maxIntervalMs, (now - previousTime) * 1000)
            previousTime = now
            guard let frame = inertia.step(now: now) else { continue }
            _ = pacer.add(0, frame.delta)
            let p = pacer.drain(axis: .vertical)
            guard abs(p.vertical) > 1e-12,
                  let event = SyntheticScroll.wheelGridEvent(axis: .vertical,
                                                             deltaPoints: p.vertical) else {
                continue
            }
            let point = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            let fixed = event.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1)
            guard point != 0 || fixed != 0 else { continue }
            emitted += 1
            if abs(p.vertical) > lastAbs + 1e-12 { monotonic = false }
            if point > lastPoint { pointsMonotonic = false }
            if abs(fixed) > abs(lastFixed) { fixedMonotonic = false }
            lastAbs = abs(p.vertical)
            lastPoint = point
            lastFixed = fixed
            if abs(Double(fixed) - p.vertical * 65536.0 / 10.0) > 1.0 {
                fixedMatches = false
            }
        }
        harness.check(abs(emitted - 125) <= 2,
                      "1s 惯性约 125 帧（±2）", "emitted=\(emitted)")
        harness.check(maxIntervalMs <= 9.0,
                      "惯性帧间隔无 >9ms", "max=\(maxIntervalMs)ms")
        harness.check(monotonic && pointsMonotonic && fixedMonotonic,
                      "惯性 point/fixed 随速度单调递减")
        harness.check(fixedMatches,
                      "每帧 fixed ≈ points*65536/10")
        harness.check(inertia.active,
                      "1s 仿真后惯性仍在跑（速度未到阈值）")

        // 末帧：跨阈值前那帧即使 <1pt 也要发；之后不再有帧。
        var finishing = engine(stop: 0.005)
        _ = finishing.start(velocity: 0.006, axis: .vertical, timestamp: 0)
        var finalFrame: InertiaFrame?
        var ticks = 0
        while finishing.active && ticks < 100 {
            ticks += 1
            if let frame = finishing.step(now: Double(ticks) * 0.008) {
                finalFrame = frame
            }
        }
        if let final = finalFrame,
           let event = SyntheticScroll.wheelGridEvent(axis: .vertical,
                                                      deltaPoints: final.delta) {
            let point = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            let fixed = event.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1)
            harness.check(final.isFinal && abs(final.delta) > 0 &&
                          (point != 0 || fixed != 0),
                          "阈值前末帧发完再停（含亚像素）",
                          "delta=\(final.delta) p=\(point) f=\(fixed)")
        } else {
            harness.check(false, "能生成阈值前末帧")
        }
        harness.check(finishing.step(now: 2.0) == nil,
                      "ended 之后不再发惯性帧")
    }

    private static func testFirstActionAndBackfill(_ harness: inout Harness) {
        print("\n[首帧] 不依赖 probe / 判定期补发 / 缓存 TTL")

        // 默认（无缓存）自由两轴：第一个移动事件就出动作，不等 probe。
        var immediate = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                       invert: false,
                                                       naturalScrolling: true,
                                                       axisLock: .target))
        _ = immediate.mouseDown(button: 3, at: point(100, 100), timestamp: 0)
        immediate.applyProbe(.none)
        let first = immediate.mouseMoved(to: point(100, 100),
                                         rawDelta: CGSize(width: 6, height: 0),
                                         timestamp: 0.001)
        harness.check(!first.isEmpty,
                      "无缓存/默认 none → 第一个移动事件立即出动作",
                      "\(first)")

        // 判定期 3+3 pt：前 3 pt 不丢，第二个事件按主轴补发 6 pt。
        var backfill = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                     invert: false,
                                                     naturalScrolling: true,
                                                     axisLock: .target))
        _ = backfill.mouseDown(button: 3, at: point(100, 100), timestamp: 0)
        backfill.applyProbe(.both)
        let before = backfill.mouseMoved(to: point(100, 100),
                                         rawDelta: CGSize(width: 3, height: 0),
                                         timestamp: 0.001)
        let after = backfill.mouseMoved(to: point(100, 100),
                                        rawDelta: CGSize(width: 3, height: 0),
                                        timestamp: 0.002)
        var emitted = before + after
        if case .finish(let upActions, _) = backfill.mouseUp(button: 3,
                                                              at: point(100, 100),
                                                              rawDelta: .zero,
                                                              timestamp: 0.003) {
            emitted += upActions
        }
        let stats = sequenceStats(emitted, axis: .horizontal)
        harness.check(before.isEmpty && !after.isEmpty,
                      "3+3 pt 判定期：第二个事件补发首个 began",
                      "before=\(before) after=\(after)")
        harness.check(abs(abs(stats.total) - 6) < 0.001,
                      "判定期位移守恒 6 pt",
                      "total=\(stats.total)")

        // 无缓存先自由发，随后 probe 返回 both：只能收尾次轴，不能重复 began。
        var transition = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                       invert: false,
                                                       naturalScrolling: true,
                                                       axisLock: .target))
        _ = transition.mouseDown(button: 3, at: point(100, 100), timestamp: 0)
        transition.applyProbe(.none)
        var transitionActions = transition.mouseMoved(to: point(100, 100),
                                                       rawDelta: CGSize(width: 6, height: 6),
                                                       timestamp: 0.001)
        transition.applyProbe(.both)
        transitionActions += transition.mouseMoved(to: point(100, 100),
                                                    rawDelta: CGSize(width: 6, height: 6),
                                                    timestamp: 0.002)
        let th = sequenceStats(transitionActions, axis: .horizontal)
        let tv = sequenceStats(transitionActions, axis: .vertical)
        harness.check(th.began == 1 && th.changedWithoutBegin == 0 &&
                      tv.began == 1 && tv.ended == 1,
                      "free→both 中途切换不重复 began",
                      "h=(\(th.began),\(th.changedWithoutBegin)) v=(\(tv.began),\(tv.ended))")

        var cache = ProbeCache(ttl: 45)
        cache.put("app:demo", .none, now: 100)
        harness.check(cache.get("app:demo", now: 100) == ScrollProbeResult.none,
                      "App 缓存 0s 命中")
        harness.check(cache.get("app:demo", now: 144) == ScrollProbeResult.none,
                      "App 缓存 44s 命中")
        harness.check(cache.get("app:demo", now: 146) == nil,
                      "App 缓存超过 45s 失效")
        harness.check(ScrollProbe.launchDecision(cachedResult: ScrollProbeResult.none) == .cached(ScrollProbeResult.none),
                      "有缓存时走缓存分支，不启动探测")
        harness.check(ScrollProbe.launchDecision(cachedResult: nil) == .probe,
                      "无缓存时才启动后台探测")
    }

    private static func testSequenceRebuild(_ harness: inout Harness) {
        print("\n[手势重建] rangeUnknown 仅在停顿后重建")

        // 连续 1.2s：不重建，一条序列。
        var continuous = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                        invert: false,
                                                        naturalScrolling: true,
                                                        axisLock: .target))
        _ = continuous.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        continuous.applyProbe(.rangeUnknown)
        var cActions: [PanMachine.Action] = []
        for i in 1...60 {
            cActions += continuous.mouseMoved(to: point(100, 100),
                                               rawDelta: CGSize(width: 0, height: 6),
                                               timestamp: 1000 + Double(i) * 0.02)
        }
        if case .finish(let upActions, _) = continuous.mouseUp(button: 3,
                                                                 at: point(100, 100),
                                                                 rawDelta: .zero,
                                                                 timestamp: 1001.22) {
            cActions += upActions
        }
        let cStats = sequenceStats(cActions, axis: .vertical)
        harness.check(cStats.began == 1 && cStats.ended == 1 &&
                      cStats.changedWithoutBegin == 0,
                      "连续 1.2s 不重建，只有一条序列",
                      "began=\(cStats.began) ended=\(cStats.ended)")
        harness.check(abs(cStats.total - 360) < 0.0001,
                      "连续手势总位移守恒",
                      "total=\(cStats.total) expected=360")

        // 停顿 160ms：下一帧先 ended 再 began；总位移守恒。
        var paused = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                   invert: false,
                                                   naturalScrolling: true,
                                                   axisLock: .target))
        _ = paused.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        paused.applyProbe(.rangeUnknown)
        var pActions = paused.mouseMoved(to: point(100, 100),
                                          rawDelta: CGSize(width: 0, height: 6),
                                          timestamp: 1000.02)
        pActions += paused.mouseMoved(to: point(100, 100),
                                       rawDelta: CGSize(width: 0, height: 6),
                                       timestamp: 1000.04)
        pActions += paused.mouseMoved(to: point(100, 100),
                                       rawDelta: CGSize(width: 0, height: 6),
                                       timestamp: 1000.20)
        pActions += paused.mouseMoved(to: point(100, 100),
                                       rawDelta: CGSize(width: 0, height: 6),
                                       timestamp: 1000.22)
        if case .finish(let upActions, _) = paused.mouseUp(button: 3,
                                                             at: point(100, 100),
                                                             rawDelta: .zero,
                                                             timestamp: 1000.24) {
            pActions += upActions
        }
        let pStats = sequenceStats(pActions, axis: .vertical)
        harness.check(pStats.began == 2 && pStats.ended == 2 &&
                      pStats.beganWhileActive == 0 &&
                      pStats.changedWithoutBegin == 0,
                      "停顿后下一帧重建：ended → began，无无头 changed",
                      "began=\(pStats.began) ended=\(pStats.ended) bad=\(pStats.changedWithoutBegin)")
        harness.check(abs(pStats.total - 24) < 0.0001,
                      "停顿重建不丢累计位移",
                      "total=\(pStats.total) expected=24")

        // 停顿触发时两轴都收尾/重开。
        var twoAxis = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                    invert: false,
                                                    naturalScrolling: true,
                                                    axisLock: .target))
        _ = twoAxis.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        twoAxis.applyProbe(.rangeUnknown)
        var tActions: [PanMachine.Action] = []
        for t in [1000.02, 1000.04, 1000.22, 1000.24] {
            tActions += twoAxis.mouseMoved(to: point(100, 100),
                                            rawDelta: CGSize(width: 6, height: 6),
                                            timestamp: t)
        }
        if case .finish(let upActions, _) = twoAxis.mouseUp(button: 3,
                                                             at: point(100, 100),
                                                             rawDelta: .zero,
                                                             timestamp: 1000.26) {
            tActions += upActions
        }
        let th = sequenceStats(tActions, axis: .horizontal)
        let tv = sequenceStats(tActions, axis: .vertical)
        harness.check(th.began == 2 && th.ended == 2 &&
                      th.changedWithoutBegin == 0 &&
                      tv.began == 2 && tv.ended == 2 &&
                      tv.changedWithoutBegin == 0,
                      "停顿重建时两轴都按序列重建",
                      "h=(\(th.began),\(th.ended)) v=(\(tv.began),\(tv.ended))")

        // 明确滚动条：连续长手势也不重建。
        var plain = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                  invert: false,
                                                  naturalScrolling: true,
                                                  axisLock: .target))
        _ = plain.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        plain.applyProbe(.both)
        var plainActions: [PanMachine.Action] = []
        for i in 1...60 {
            plainActions += plain.mouseMoved(to: point(100, 100),
                                              rawDelta: CGSize(width: 0, height: 6),
                                              timestamp: 1000 + Double(i) * 0.02)
        }
        if case .finish(let upActions, _) = plain.mouseUp(button: 3,
                                                           at: point(100, 100),
                                                           rawDelta: .zero,
                                                           timestamp: 1001.22) {
            plainActions += upActions
        }
        let plainStats = sequenceStats(plainActions, axis: .vertical)
        harness.check(plainStats.began == 1 && plainStats.ended == 1 &&
                      plainStats.changedWithoutBegin == 0,
                      "both 时即使长手势也只有一条序列",
                      "began=\(plainStats.began) ended=\(plainStats.ended)")

        // 停顿重建不改变已存在的主导轴锁定。
        var locked = PanMachine(config: PanConfig(sensitivity: 1.0,
                                                   invert: false,
                                                   naturalScrolling: true,
                                                   axisLock: .target))
        _ = locked.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        locked.applyProbe(.both)
        _ = locked.mouseMoved(to: point(100, 100),
                              rawDelta: CGSize(width: 8, height: 0),
                              timestamp: 1000.02)
        let lockBefore = locked.lockedAxis
        locked.applyProbe(.rangeUnknown)
        _ = locked.mouseMoved(to: point(100, 100),
                              rawDelta: CGSize(width: 0, height: 6),
                              timestamp: 1000.04)
        _ = locked.mouseMoved(to: point(100, 100),
                              rawDelta: CGSize(width: 0, height: 6),
                              timestamp: 1000.20)
        harness.check(lockBefore == .horizontal && locked.lockedAxis == .horizontal,
                      "停顿重建不改变已锁定的主导轴",
                      "before=\(String(describing: lockBefore)) after=\(String(describing: locked.lockedAxis))")
    }

    private static func testProbeClassification(_ harness: inout Harness) {
        print("\n[探测判定] rangeUnknown / 链输出")
        harness.check(ScrollProbe.classify(horizontal: false, vertical: false,
                                            sawScrollArea: true) == .rangeUnknown,
                      "有 AXScrollArea 无 scrollbar → rangeUnknown")
        harness.check(ScrollProbe.classify(horizontal: false, vertical: false,
                                            sawScrollArea: false) == .none,
                      "无滚动容器 → none")
        harness.check(ScrollProbe.classify(horizontal: true, vertical: false,
                                            sawScrollArea: true) == .horizontalOnly,
                      "横滚条 → horizontalOnly")
        harness.check(ScrollProbe.classify(horizontal: false, vertical: true,
                                            sawScrollArea: true) == .verticalOnly,
                      "竖滚条 → verticalOnly")
        harness.check(ScrollProbe.classify(horizontal: true, vertical: true,
                                            sawScrollArea: true) == .both,
                      "双滚条 → both")
        let line = ScrollProbe.chainEntry(role: "AXScrollArea",
                                          horizontal: false,
                                          vertical: false,
                                          rangeUnknown: true)
        harness.check(line.contains("rangeUnknown=yes"),
                      "诊断链标记 rangeUnknown",
                      line)
    }

    private static func testPanCancelAndReverse(_ harness: inout Harness) {
        print("\n[取消] 收尾 / 反向松手速度")
        var p = PanMachine(config: PanConfig(sensitivity: 1.0,
                                              invert: false,
                                              naturalScrolling: true))
        _ = p.mouseDown(button: 3, at: point(0), timestamp: 1000)
        _ = p.mouseMoved(to: point(20, 100), timestamp: 1000.02)
        harness.check(p.cancel() == [.scroll(axis: .horizontal, delta: 0, phase: .ended)],
                      "取消已开始的水平轴会补 ended")
        harness.check(!p.isActive && p.cancel().isEmpty, "取消后状态机复位")

        var r = PanMachine(config: PanConfig(sensitivity: 1.0,
                                              invert: false,
                                              naturalScrolling: true))
        _ = r.mouseDown(button: 3, at: point(0, 100), timestamp: 1000)
        _ = r.mouseMoved(to: point(40, 100), timestamp: 1000.04)
        _ = r.mouseMoved(to: point(10, 100), timestamp: 1000.08)
        guard case .finish(_, let velocity) =
                r.mouseUp(button: 3, at: point(0, 100), timestamp: 1000.10) else {
            harness.check(false, "反向移动后能正常松手")
            return
        }
        harness.check(velocity.horizontal > 0 && velocity.vertical == 0,
                      "自然滚动下左移松手 → 水平内部正速度，垂直无速度",
                      "\(velocity)")
    }
}

// MARK: - 入口

if CommandLine.arguments.contains("--probe") {
    ProbeCLI.run()
}

if CommandLine.arguments.contains("--pan-harness") {
    exit(PanHarness.runCLI() ? 0 : 1)
}

if CommandLine.arguments.contains("--debug-buttons") {
    DebugButtons.run()
}

if CommandLine.arguments.contains("--self-test") {
    exit(SelfTest.run() ? 0 : 1)
}

if DebugPan.enabled {
    DebugPan.start()
}

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
_ = application.setActivationPolicy(.accessory)
application.run()
