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

/// UIScrollView 语义的惯性参数。
/// 速度单位 pt/ms；decelerationRate 是每毫秒速度保留比例。
struct InertiaConfig {
    var decelerationRate: Double   // 0.998 标准 / 0.990 快速，单位 1/ms
    var maxVelocity: Double        // pt/ms 上限
    var stopThreshold: Double      // pt/ms 停止阈值

    static let standardRate = 0.998
    static let fastRate = 0.990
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

/// 动量阶段。值与 CGMomentumScrollPhase 一致。
enum MomentumPhase: Int64 {
    case began = 1
    case changed = 2
    case ended = 3
}

enum MomentumGate {
    /// gesture momentum 不允许 0 delta 的 changed；ended 只在已有序列时发一次。
    static func shouldPost(pixels: Int, phase: MomentumPhase, begun: Bool) -> Bool {
        if phase == .ended { return begun }
        return pixels != 0
    }
}

struct InertiaFrame {
    let delta: Double          // 本帧应滚动的点数（水平轴内部以「向右为正」）
    let axis: ScrollAxis       // 本帧作用的轴
    let phase: MomentumPhase   // 本帧建议的 momentum phase
    let isFinal: Bool          // 本帧之后需要补一个 ended
}

/// 纯逻辑积分器：不碰 CGEvent、不碰 Timer，自检直接驱动它。
/// 物理：v 单位 pt/ms，v(t) = v0 * rate^t；位移用指数积分闭式：
/// Δ = v * (rate^dt - 1) / ln(rate)。
struct InertiaEngine {
    var config: InertiaConfig
    private(set) var velocity: Double = 0      // pt/ms
    private(set) var active = false
    private(set) var axis: ScrollAxis = .vertical
    private(set) var frameIndex = 0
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
        frameIndex = 0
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

        let phase: MomentumPhase = frameIndex == 0 ? .began : .changed
        frameIndex += 1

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

        return InertiaFrame(delta: delta, axis: axis, phase: phase, isFinal: isFinal)
    }

    /// 立即取消。返回取消前是否真的有惯性在跑。
    @discardableResult
    mutating func cancel() -> Bool {
        let wasActive = active
        velocity = 0
        active = false
        frameIndex = 0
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

enum EmitMode: String {
    case gesture
    case wheelGrid

    var title: String {
        switch self {
        case .gesture: return "手势"
        case .wheelGrid: return "滚轮格"
        }
    }
}

enum PassthroughMode: String, CaseIterable {
    case automatic
    case gesture
    case wheelGrid

    var title: String {
        switch self {
        case .automatic: return "自动（无相位 continuous，默认）"
        case .gesture: return "手势（相位流，旧行为）"
        case .wheelGrid: return "滚轮格（无相位 continuous）"
        }
    }

    /// 默认自动对所有探测结果都用无相位 continuous；相位流只在手动选「手势」时开启。
    func resolve(probe: ScrollProbeResult?) -> EmitMode {
        switch self {
        case .gesture: return .gesture
        case .wheelGrid: return .wheelGrid
        case .automatic: return .wheelGrid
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

    static let sensitivityRange = 0.5...3.0
    static let defaultInvert = false
    static let defaultNaturalScrolling = true
    static let defaultAxisLock = AxisLockMode.target

    init(enabled: Bool = true,
         buttonNumber: Int64 = PanButtonMigration.defaultButton,
         sensitivity: Double = 1.25,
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
    static let defaultButton: Int64 = 3
    static let validRange: ClosedRange<Int64> = 0...31

    struct Result: Equatable {
        let button: Int64
        let needsWrite: Bool
    }

    /// 新键优先；没有新键时沿用旧的 backButtonNumber；都没有则默认后退键。
    static func resolve(storedPan: Int64?, legacyBack: Int64?) -> Result {
        if let storedPan {
            return Result(button: clamp(storedPan), needsWrite: false)
        }
        if let legacyBack {
            return Result(button: clamp(legacyBack), needsWrite: true)
        }
        return Result(button: defaultButton, needsWrite: false)
    }

    static func clamp(_ button: Int64) -> Int64 {
        min(max(button, validRange.lowerBound), validRange.upperBound)
    }
}

/// 学习/捕获按键：只在按下时记录一次，并吞掉这次点击的 up/drag。
struct ButtonCapture {
    private(set) var isCapturing = false
    private(set) var awaitingUp: Int64?

    mutating func begin() {
        isCapturing = true
        awaitingUp = nil
    }

    mutating func offerDown(button: Int64) -> Bool {
        guard isCapturing, PanButtonMigration.validRange.contains(button) else {
            return false
        }
        isCapturing = false
        awaitingUp = button
        return true
    }

    mutating func offerUp(button: Int64) -> Bool {
        guard awaitingUp == button else { return false }
        awaitingUp = nil
        return true
    }

    func shouldSwallowDrag(button: Int64) -> Bool {
        awaitingUp == button
    }

    mutating func cancel() {
        isCapturing = false
        awaitingUp = nil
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

    static func momentumEvent(axis: ScrollAxis,
                              deltaPoints: Int,
                              phase: MomentumPhase) -> CGEvent? {
        makeEvent(axis: axis,
                  deltaPoints: Double(deltaPoints),
                  scrollPhase: 0,
                  momentumPhase: phase.rawValue)
    }

    static func gestureEvent(axis: ScrollAxis,
                             deltaPoints: Int,
                             phase: GesturePhase) -> CGEvent? {
        makeEvent(axis: axis,
                  deltaPoints: Double(deltaPoints),
                  scrollPhase: phase.rawValue,
                  momentumPhase: 0)
    }

    /// 滚轮格：continuous=1 + 像素字段，零 phase/momentum（OpenLogi 的无相位 continuous）。
    /// 亚像素由 fixed 承载：point 取整，fixed = points*65536/10。
    static func wheelGridEvent(axis: ScrollAxis, deltaPoints: Double) -> CGEvent? {
        makeEvent(axis: axis,
                  deltaPoints: deltaPoints,
                  scrollPhase: 0,
                  momentumPhase: 0,
                  continuous: true)
    }

    static func wheelGridEvent(axis: ScrollAxis, deltaPoints: Int) -> CGEvent? {
        wheelGridEvent(axis: axis, deltaPoints: Double(deltaPoints))
    }

    private static func makeEvent(axis: ScrollAxis,
                                  deltaPoints: Double,
                                  scrollPhase: Int64,
                                  momentumPhase: Int64,
                                  continuous: Bool = true) -> CGEvent? {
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
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: continuous ? 1 : 0)
        // OpenLogi 实测写序：先整数行，再 fixed-point，最后 point；
        // point 最后写才是权威值，否则 <10pt 会被 8pt/行量化掉。
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: axis1Point / 10)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: axis2Point / 10)
        event.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1, value: axis1Fixed)
        event.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis2, value: axis2Fixed)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: axis1Point)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: axis2Point)

        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        mark(event)
        return event
    }

    /// 给重放的触发键点击打标记，避免被自己的 tap 再当成触发键按下。
    static func markForReplay(_ event: CGEvent) {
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
        guard let cg = SyntheticScroll.gestureEvent(axis: .horizontal,
                                                     deltaPoints: Int(delta.rounded()),
                                                     phase: phase),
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
              case let .scroll(axis, delta, phase) = action,
              axis == .horizontal,
              let cg = SyntheticScroll.gestureEvent(axis: axis,
                                                     deltaPoints: Int(delta.rounded()),
                                                     phase: phase),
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
        }), case let .scroll(_, delta, phase) = action,
              let cg = SyntheticScroll.gestureEvent(axis: axis,
                                                     deltaPoints: Int(delta.rounded()),
                                                     phase: phase),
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
            ("发出的水平事件带连续/phase/pointDeltaAxis2", maxRight.isContinuous == 1 &&
             maxRight.scrollPhase == GesturePhase.began.rawValue &&
             maxRight.fieldAxis2 < 0 && maxRight.actionPhase == .began,
             String(format: "continuous=%lld scrollPhase=%lld axis2=%lld actionPhase=%d",
                    maxRight.isContinuous, maxRight.scrollPhase,
                    maxRight.fieldAxis2, maxRight.actionPhase.rawValue)),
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
        bit(.mouseMoved)

    static let includesScrollWheel: Bool = (mask & bit(.scrollWheel)) != 0
}

// MARK: - 菜单栏 App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Key {
        static let enabled = "enabled"
        static let rate = "decelerationRate"
        static let maxVelocity = "maxVelocity"
        static let stopSpeed = "stopSpeed"          // pt/s，便于人读
        static let panSensitivity = "panSensitivity"
        static let panInvert = "panDirectionInvert"
        static let panButton = "panButtonNumber"
        static let axisLock = "axisLockMode"
        static let passthrough = "passthroughMode"
        static let legacyBackButton = "backButtonNumber"
    }

    private struct AxisRuntime {
        var engine: InertiaEngine
        var momentumBegun = false
        var remainder = 0.0

        init(config: InertiaConfig) {
            engine = InertiaEngine(config: config)
        }
    }

    private static let rateChoices: [(rate: Double, label: String)] = [
        (InertiaConfig.standardRate, "标准（0.998 /ms）"),
        (InertiaConfig.fastRate, "快速（0.990 /ms）"),
    ]
    private static let maxVelocityChoices: [Double] = [2, 4, 6, 8, 12, 16]
    private static let stopSpeedChoices: [Double] = [1, 3, 5, 10, 20, 50]   // pt/s
    private static let panSensitivityChoices: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    private let defaults = UserDefaults.standard
    private var verticalAxis = AxisRuntime(config: InertiaConfig())
    private var horizontalAxis = AxisRuntime(config: InertiaConfig())
    private var panMachine = PanMachine(config: PanConfig())

    private var enabled = true
    private var decelerationRate = InertiaConfig.standardRate
    private var maxVelocity = 8.0
    private var stopSpeed = 5.0                    // pt/s
    private var panSensitivity = 1.25
    private var panInvert = PanConfig.defaultInvert
    private var panButtonNumber: Int64 = PanButtonMigration.defaultButton
    private var axisLock = PanConfig.defaultAxisLock
    private var passthroughMode = PassthroughMode.automatic
    private var gestureEmitMode = EmitMode.gesture
    private var gestureProbeResult: ScrollProbeResult?

    private var trusted = false
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var permissionTimer: Timer?
    private var stepTimer: Timer?

    private var panHorizontalRemainder = 0.0
    private var panVerticalRemainder = 0.0
    private var panDownEvent: CGEvent?
    private var replayGuardUntil: CFAbsoluteTime = 0
    private var detectedButtons: Set<Int64> = []
    private var buttonCapture = ButtonCapture()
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
    private var gestureInputHorizontal = 0.0
    private var gestureInputVertical = 0.0
    private var gestureEmittedHorizontal = 0.0
    private var gestureEmittedVertical = 0.0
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
    private var statusMenuItem: NSMenuItem!
    private var toggleMenuItem: NSMenuItem!
    private var rateMenu: NSMenu!
    private var maxVelocityMenu: NSMenu!
    private var thresholdMenu: NSMenu!
    private var panButtonMenu: NSMenu!
    private var panSensitivityMenu: NSMenu!
    private var panInvertItem: NSMenuItem!
    private var axisLockMenu: NSMenu!
    private var passthroughMenu: NSMenu!

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: [
            Key.enabled: true,
            Key.rate: InertiaConfig.standardRate,
            Key.maxVelocity: 8.0,
            Key.stopSpeed: 5.0,
            Key.panSensitivity: 1.25,
            Key.panInvert: PanConfig.defaultInvert,
            Key.axisLock: PanConfig.defaultAxisLock.rawValue,
            Key.passthrough: PassthroughMode.automatic.rawValue,
        ])
        loadSettings()
        setupStatusItem()
        startPermissionPolling()
        refreshEnvironment(force: true)
        installPrewarmObservers()
        if DebugPan.enabled {
            let pan = panMachine.config
            DebugPan.log("config enabled=\(enabled) button=\(panButtonNumber) sensitivity=\(panSensitivity) invert=\(panInvert) natural=\(pan.naturalScrolling) axisLock=\(pan.axisLock.rawValue) passthrough=\(passthroughMode.rawValue) clickThreshold=\(pan.clickDistanceThreshold) tap=\(tap != nil) ax=\(AXIsProcessTrusted())")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        setPanActiveForPrewarm(false)
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = nil
        buttonCapture.cancel()
        cancelPan()
        stopAllInertia()
        destroyTap()
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    private func loadSettings() {
        enabled = defaults.bool(forKey: Key.enabled)
        let config = InertiaConfig(
            decelerationRate: defaults.double(forKey: Key.rate),
            maxVelocity: defaults.double(forKey: Key.maxVelocity),
            stopThreshold: defaults.double(forKey: Key.stopSpeed) / 1000.0
        ).sanitized()
        decelerationRate = config.decelerationRate
        maxVelocity = config.maxVelocity
        stopSpeed = config.stopThreshold * 1000.0
        verticalAxis.engine.config = config
        horizontalAxis.engine.config = config

        // 一次性迁移：新键不存在时沿用旧的 backButtonNumber。
        let storedPan = (defaults.object(forKey: Key.panButton) as? NSNumber)?.int64Value
        let legacyBack = (defaults.object(forKey: Key.legacyBackButton) as? NSNumber)?.int64Value
        let resolved = PanButtonMigration.resolve(storedPan: storedPan,
                                                  legacyBack: legacyBack)
        panButtonNumber = resolved.button
        if resolved.needsWrite {
            defaults.set(Int(panButtonNumber), forKey: Key.panButton)
        }

        panInvert = defaults.bool(forKey: Key.panInvert)
        let axisLockRaw = defaults.string(forKey: Key.axisLock) ?? ""
        if let mode = AxisLockMode(rawValue: axisLockRaw) {
            axisLock = mode
        } else if axisLockRaw == "auto" {
            // 旧版的“自动”就是主导轴锁定，保留它的行为。
            axisLock = .dominant
        } else {
            axisLock = PanConfig.defaultAxisLock
        passthroughMode = .automatic
        }
        passthroughMode = PassthroughMode(rawValue: defaults.string(forKey: Key.passthrough) ?? "")
            ?? .automatic
        let pan = PanConfig(
            enabled: enabled,
            buttonNumber: panButtonNumber,
            sensitivity: defaults.double(forKey: Key.panSensitivity),
            invert: panInvert,
            naturalScrolling: SystemSettings.isNaturalScrolling(),
            maxVelocity: config.maxVelocity * 1000.0,
            axisLock: axisLock
        ).sanitized()
        panSensitivity = pan.sensitivity
        panInvert = pan.invert
        panButtonNumber = pan.buttonNumber
        panMachine.config = pan
    }

    private func persistSettings() {
        defaults.set(enabled, forKey: Key.enabled)
        defaults.set(decelerationRate, forKey: Key.rate)
        defaults.set(maxVelocity, forKey: Key.maxVelocity)
        defaults.set(stopSpeed, forKey: Key.stopSpeed)
        defaults.set(panSensitivity, forKey: Key.panSensitivity)
        defaults.set(panInvert, forKey: Key.panInvert)
        defaults.set(Int(panButtonNumber), forKey: Key.panButton)
        defaults.set(axisLock.rawValue, forKey: Key.axisLock)
        defaults.set(passthroughMode.rawValue, forKey: Key.passthrough)
    }

    private func applyConfig() {
        let config = InertiaConfig(
            decelerationRate: decelerationRate,
            maxVelocity: maxVelocity,
            stopThreshold: stopSpeed / 1000.0
        ).sanitized()
        verticalAxis.engine.config = config
        horizontalAxis.engine.config = config
        panMachine.config = PanConfig(
            enabled: enabled,
            buttonNumber: panButtonNumber,
            sensitivity: panSensitivity,
            invert: panInvert,
            naturalScrolling: SystemSettings.isNaturalScrolling(),
            maxVelocity: config.maxVelocity * 1000.0,
            axisLock: axisLock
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

        statusMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())

        toggleMenuItem = NSMenuItem(title: "启用侧键平移",
                                    action: #selector(toggleEnabled),
                                    keyEquivalent: "")
        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)
        menu.addItem(.separator())
        let inertiaHeader = NSMenuItem(title: "平移惯性（侧键拖动）",
                                       action: nil,
                                       keyEquivalent: "")
        inertiaHeader.isEnabled = false
        menu.addItem(inertiaHeader)

        let rateRoot = NSMenuItem(title: "手感预设", action: nil, keyEquivalent: "")
        rateMenu = NSMenu(title: "手感预设")
        for item in Self.rateChoices {
            rateMenu.addItem(choice(title: item.label,
                                    action: #selector(pickRate(_:)),
                                    value: item.rate))
        }
        rateRoot.submenu = rateMenu
        menu.addItem(rateRoot)

        let maxRoot = NSMenuItem(title: "最大速度", action: nil, keyEquivalent: "")
        maxVelocityMenu = NSMenu(title: "最大速度")
        for value in Self.maxVelocityChoices {
            maxVelocityMenu.addItem(choice(title: String(format: "%.0f pt/ms", value),
                                           action: #selector(pickMaxVelocity(_:)),
                                           value: value))
        }
        maxRoot.submenu = maxVelocityMenu
        menu.addItem(maxRoot)

        let thresholdRoot = NSMenuItem(title: "停止阈值", action: nil, keyEquivalent: "")
        thresholdMenu = NSMenu(title: "停止阈值")
        for value in Self.stopSpeedChoices {
            thresholdMenu.addItem(choice(title: String(format: "%.0f pt/s", value),
                                         action: #selector(pickThreshold(_:)),
                                         value: value))
        }
        thresholdRoot.submenu = thresholdMenu
        menu.addItem(thresholdRoot)

        menu.addItem(.separator())
        let panHeader = NSMenuItem(title: "侧键平移（按住平移按键 + 拖动）",
                                   action: nil,
                                   keyEquivalent: "")
        panHeader.isEnabled = false
        menu.addItem(panHeader)

        let panButtonRoot = NSMenuItem(title: "平移按键",
                                       action: nil,
                                       keyEquivalent: "")
        panButtonMenu = NSMenu(title: "平移按键")
        panButtonRoot.submenu = panButtonMenu
        menu.addItem(panButtonRoot)
        rebuildPanButtonMenu()

        let panSensitivityRoot = NSMenuItem(title: "侧键灵敏度（两轴）",
                                            action: nil,
                                            keyEquivalent: "")
        panSensitivityMenu = NSMenu(title: "侧键灵敏度（两轴）")
        for value in Self.panSensitivityChoices {
            panSensitivityMenu.addItem(choice(title: String(format: "%.2f×", value),
                                              action: #selector(pickPanSensitivity(_:)),
                                              value: value))
        }
        panSensitivityRoot.submenu = panSensitivityMenu
        menu.addItem(panSensitivityRoot)

        let axisLockRoot = NSMenuItem(title: "轴锁定",
                                      action: nil,
                                      keyEquivalent: "")
        axisLockMenu = NSMenu(title: "轴锁定")
        for mode in AxisLockMode.allCases {
            let item = NSMenuItem(title: mode.title,
                                  action: #selector(pickAxisLock(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            axisLockMenu.addItem(item)
        }
        axisLockRoot.submenu = axisLockMenu
        menu.addItem(axisLockRoot)

        let passthroughRoot = NSMenuItem(title: "穿透模式（相位流默认关）",
                                         action: nil,
                                         keyEquivalent: "")
        passthroughMenu = NSMenu(title: "穿透模式")
        for mode in PassthroughMode.allCases {
            let item = NSMenuItem(title: mode.title,
                                  action: #selector(pickPassthrough(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            passthroughMenu.addItem(item)
        }
        passthroughRoot.submenu = passthroughMenu
        menu.addItem(passthroughRoot)

        panInvertItem = NSMenuItem(title: "平移方向反转",
                                   action: #selector(togglePanInvert),
                                   keyEquivalent: "")
        panInvertItem.target = self
        menu.addItem(panInvertItem)

        menu.addItem(.separator())
        let restore = NSMenuItem(title: "恢复默认",
                                 action: #selector(restoreDefaults),
                                 keyEquivalent: "")
        restore.target = self
        menu.addItem(restore)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 Wheel Inertia",
                              action: #selector(quit),
                              keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func choice(title: String, action: Selector, value: Double) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = NSNumber(value: value)
        return item
    }

    private func intChoice(title: String, action: Selector, value: Int64) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = NSNumber(value: value)
        return item
    }

    private func updateMenu() {
        guard statusMenuItem != nil else { return }

        let tooltip: String
        if !trusted {
            statusMenuItem.title = "⚠️ 未获辅助功能权限 — 点此授权"
            statusMenuItem.isEnabled = true
            statusMenuItem.action = #selector(openAccessibilitySettings)
            statusMenuItem.target = self
            tooltip = "Wheel Inertia — 需要辅助功能权限（点菜单图标授权）"
        } else if !enabled {
            statusMenuItem.title = "⏸ 已停用（不拦截任何事件）"
            statusMenuItem.isEnabled = false
            statusMenuItem.action = nil
            tooltip = "Wheel Inertia — 惯性/横滚已停用"
        } else if tap == nil {
            statusMenuItem.title = "⚠️ 事件监听未启动 — 点此重试"
            statusMenuItem.isEnabled = true
            statusMenuItem.action = #selector(retryTap)
            statusMenuItem.target = self
            tooltip = "Wheel Inertia — 事件监听未启动"
        } else {
            statusMenuItem.title = "✅ 辅助功能已授权"
            statusMenuItem.isEnabled = false
            statusMenuItem.action = nil
            tooltip = "Wheel Inertia — 侧键平移已启用"
        }

        toggleMenuItem.state = enabled ? .on : .off
        mark(rateMenu, value: decelerationRate)
        mark(maxVelocityMenu, value: maxVelocity)
        mark(thresholdMenu, value: stopSpeed)
        mark(panSensitivityMenu, value: panSensitivity)
        markInt(panButtonMenu, value: panButtonNumber)
        for item in axisLockMenu.items {
            if let raw = item.representedObject as? String {
                item.state = raw == axisLock.rawValue ? .on : .off
            }
        }
        for item in passthroughMenu.items {
            if let raw = item.representedObject as? String {
                item.state = raw == passthroughMode.rawValue ? .on : .off
            }
        }
        panInvertItem.state = panInvert ? .on : .off
        statusItem.button?.toolTip = buttonCapture.isCapturing
            ? "Wheel Inertia — 正在捕获按键，请按一个鼠标键"
            : tooltip
    }

    private func mark(_ submenu: NSMenu, value: Double) {
        for item in submenu.items {
            guard let number = item.representedObject as? NSNumber else { continue }
            item.state = abs(number.doubleValue - value) < 0.000001 ? .on : .off
        }
    }

    private func markInt(_ submenu: NSMenu, value: Int64) {
        for item in submenu.items {
            guard let number = item.representedObject as? NSNumber else { continue }
            item.state = number.int64Value == value ? .on : .off
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildPanButtonMenu()
        updateMenu()
    }

    private func rebuildPanButtonMenu() {
        guard panButtonMenu != nil else { return }
        panButtonMenu.removeAllItems()
        var buttons = Set<Int64>([0, 1, 2, 3, 4])
        buttons.formUnion(detectedButtons)
        buttons.insert(panButtonNumber)
        for button in buttons.sorted() {
            panButtonMenu.addItem(intChoice(title: buttonLabel(button),
                                            action: #selector(pickPanButton(_:)),
                                            value: button))
        }
        panButtonMenu.addItem(.separator())
        let learn = NSMenuItem(title: buttonCapture.isCapturing ? "等待按键…" : "学习/捕获按键…",
                               action: #selector(learnPanButton),
                               keyEquivalent: "")
        learn.target = self
        learn.isEnabled = trusted && tap != nil
        panButtonMenu.addItem(learn)
        let warning = NSMenuItem(title: "绑左右键会影响正常点击",
                                 action: nil,
                                 keyEquivalent: "")
        warning.isEnabled = false
        panButtonMenu.addItem(warning)
    }

    private func buttonLabel(_ button: Int64) -> String {
        switch button {
        case 0: return "左键 (0)"
        case 1: return "右键 (1)"
        case 2: return "中键 (2)"
        case 3: return "后退 (3)"
        case 4: return "前进 (4)"
        default: return "其他键 \(button)"
        }
    }

    // MARK: 菜单动作

    @objc private func toggleEnabled() {
        enabled.toggle()
        defaults.set(enabled, forKey: Key.enabled)
        applyConfig()
        if enabled {
            refreshEnvironment(force: true)
        } else {
            buttonCapture.cancel()
            cancelPan()
            stopAllInertia()
            destroyTap()
            updateMenu()
        }
    }

    @objc private func pickRate(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        decelerationRate = value
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func pickMaxVelocity(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        maxVelocity = value
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func pickThreshold(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        stopSpeed = value
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func pickPanButton(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.int64Value else { return }
        cancelPan()
        buttonCapture.cancel()
        panButtonNumber = PanButtonMigration.clamp(value)
        detectedButtons.insert(panButtonNumber)
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func learnPanButton() {
        buttonCapture.begin()
        updateMenu()
    }

    @objc private func pickPanSensitivity(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        panSensitivity = value
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func pickPassthrough(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = PassthroughMode(rawValue: raw) else { return }
        passthroughMode = mode
        if panMachine.isActive {
            gestureEmitMode = mode.resolve(probe: gestureProbeResult)
            if gestureEmitMode == .wheelGrid {
                syncGridAxisPolicy(reason: "manual")
            }
        }
        persistSettings()
        updateMenu()
        DebugPan.log("passthrough=\(mode.rawValue) emit=\(gestureEmitMode.rawValue)")
    }

    @objc private func pickAxisLock(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = AxisLockMode(rawValue: raw) else { return }
        axisLock = mode
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func togglePanInvert() {
        panInvert.toggle()
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func restoreDefaults() {
        cancelPan()
        enabled = true
        decelerationRate = InertiaConfig.standardRate
        maxVelocity = 8.0
        stopSpeed = 5.0
        panSensitivity = 1.25
        panInvert = PanConfig.defaultInvert
        panButtonNumber = PanButtonMigration.defaultButton
        axisLock = PanConfig.defaultAxisLock
        passthroughMode = .automatic
        applyConfig()
        persistSettings()
        stopAllInertia()
        refreshEnvironment(force: true)
    }

    @objc private func retryTap() {
        refreshEnvironment(force: true)
    }

    @objc private func openAccessibilitySettings() {
        // prompt 让本 App 出现在「辅助功能」列表里；随后把设置页直接打开。
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
        ]
        for string in candidates {
            if let url = URL(string: string), NSWorkspace.shared.open(url) {
                break
            }
        }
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

    private func refreshEnvironment(force: Bool = false) {
        let nowTrusted = AXIsProcessTrusted()
        let trustChanged = nowTrusted != trusted
        trusted = nowTrusted

        if !trusted {
            buttonCapture.cancel()
            cancelPan()
            stopAllInertia()
            if tap != nil { destroyTap() }
        } else if enabled {
            if tap == nil { createTap() }
        } else {
            buttonCapture.cancel()
            cancelPan()
            stopAllInertia()
            if tap != nil { destroyTap() }
        }

        if trustChanged || force {
            updateMenu()
        }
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

    func reenableTapAfterSystemDisable() {
        // tap 被系统临时停用期间可能漏掉 up 事件，先收尾，避免侧键状态卡住。
        buttonCapture.cancel()
        cancelPan()
        stopAllInertia()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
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

        switch event.type {
        case .scrollWheel:
            // 滚轮平滑/惯性已移除：即使被直接调用也原样放行，零合成。
            return Unmanaged.passUnretained(event)
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged,
             .mouseMoved:
            return handleMouse(event)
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
                               panMachine.isActive || buttonCapture.isCapturing))
            if relevant {
                DebugPan.log(String(format: "mouse type=%d %@ button=%lld point=(%.1f,%.1f) raw=(%.1f,%.1f) active=%@ capture=%@",
                                    event.type.rawValue,
                                    isDown ? "down" : (isUp ? "up" : "drag"),
                                    button, point.x, point.y,
                                    raw.width, raw.height,
                                    panMachine.isActive ? "yes" : "no",
                                    buttonCapture.isCapturing ? "yes" : "no"))
            }
        }

        // 重放点击刚发出时，即使系统丢掉标记也强制放行，避免“吞掉→再重放”的死循环。
        if (isDown || isUp || isDragged),
           button == panMachine.config.buttonNumber,
           CFAbsoluteTimeGetCurrent() < replayGuardUntil {
            return Unmanaged.passUnretained(event)
        }

        // 学习/捕获：下一次鼠标按下记录按键，并吞掉这次点击的 up/drag。
        if isDown, buttonCapture.offerDown(button: button) {
            DebugPan.log("swallow down button=\(button) (capture)")
            panButtonNumber = button
            detectedButtons.insert(button)
            cancelPan()
            stopAllInertia()
            applyConfig()
            persistSettings()
            rebuildPanButtonMenu()
            updateMenu()
            return nil
        }
        if isUp, buttonCapture.offerUp(button: button) {
            DebugPan.log("swallow up button=\(button) (capture)")
            return nil
        }
        if isDragged, buttonCapture.shouldSwallowDrag(button: button) {
            DebugPan.log("swallow drag button=\(button) (capture)")
            return nil
        }
        if isDown, PanButtonMigration.validRange.contains(button) {
            detectedButtons.insert(button)
        }

        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard button == panMachine.config.buttonNumber else {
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
                panHorizontalRemainder = 0
                panVerticalRemainder = 0
                panDownEvent = event.copy()
                gestureGeneration += 1
                let generation = gestureGeneration
                setPanActiveForPrewarm(true)
                gestureStartTime = CACurrentMediaTime()
                lastEmitTime = nil
                firstActionReported = false
                gestureProbeResult = nil
                gridPacer = GridPacer()
                gridFreeMode = false
                gridSelectedAxis = nil
                lastMomentumHorizontal = 0
                lastMomentumVertical = 0
                gestureInputHorizontal = 0
                gestureInputVertical = 0
                gestureEmittedHorizontal = 0
                gestureEmittedVertical = 0
                if panMachine.config.axisLock == .target {
                    let start = CACurrentMediaTime()
                    let cached = ScrollProbe.cachedResult(at: point)
                    switch ScrollProbe.launchDecision(cachedResult: cached?.result) {
                    case .cached(let result):
                        gestureProbeResult = result
                        gestureEmitMode = passthroughMode.resolve(probe: result)
                        panMachine.applyProbe(result)
                        DebugPan.log(String(format: "probe cache hit app=%@ result=%@ emit=%@ elapsed=%.1fms",
                                            cached?.key ?? "unknown", result.title,
                                            gestureEmitMode.rawValue,
                                            (CACurrentMediaTime() - start) * 1000))
                    case .probe:
                        // 没有缓存：先自由两轴，保证第一帧立刻动；探测在后台。
                        gestureEmitMode = passthroughMode.resolve(probe: nil)
                        panMachine.applyProbe(.none)
                        DebugPan.log(String(format: "probe default=none/free (no cache) emit=%@ elapsed=%.1fms",
                                            gestureEmitMode.rawValue,
                                            (CACurrentMediaTime() - start) * 1000))
                        DebugPan.log("probe start point=(\(point.x),\(point.y))")
                        ScrollProbe.request(point: point) { [weak self] result, report in
                            guard let self, self.gestureGeneration == generation,
                                  self.panMachine.isActive else { return }
                            let previousMode = self.gestureEmitMode
                            self.gestureProbeResult = result
                            self.gestureEmitMode = self.passthroughMode.resolve(probe: result)
                            self.panMachine.applyProbe(result)
                            if self.gestureEmitMode == .wheelGrid {
                                self.syncGridAxisPolicy(reason: "probe")
                            }
                            if previousMode == .gesture && self.gestureEmitMode == .wheelGrid {
                                self.switchGestureToGrid()
                            }
                            if DebugPan.enabled {
                                DebugPan.log(String(format: "probe result=%@ emit=%@ h=%@ v=%@ cache=%@ duration=%.1fms error=%@",
                                                    result.title,
                                                    self.gestureEmitMode.rawValue,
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
                } else {
                    gestureEmitMode = passthroughMode.resolve(probe: nil)
                }
                syncGridAxisPolicy(reason: "start")
                DebugPan.log("gesture start mode=\(gestureEmitMode.rawValue) entered=1 passthrough=\(passthroughMode.rawValue) axisLock=\(panMachine.config.axisLock.rawValue)")
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard button == panMachine.config.buttonNumber, panMachine.isActive else {
                return Unmanaged.passUnretained(event)
            }
            let upInput = internalGridDelta(raw)
            gestureInputHorizontal += upInput.0
            gestureInputVertical += upInput.1
            if gestureEmitMode == .wheelGrid {
                syncGridAxisPolicy(reason: "up",
                                   incomingHorizontal: upInput.0,
                                   incomingVertical: upInput.1)
            }
            let result = panMachine.mouseUp(button: button,
                                            at: point,
                                            rawDelta: raw,
                                            timestamp: timestamp)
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
            let downEvent = panDownEvent
            panDownEvent = nil
            panHorizontalRemainder = 0
            panVerticalRemainder = 0
            switch result {
            case .ignored:
                return Unmanaged.passUnretained(event)
            case .replay:
                guard let downEvent else { return Unmanaged.passUnretained(event) }
                replayTriggerClick(down: downEvent, up: event)
                return nil
            case .finish(let actions, let releaseVelocity):
                if gestureEmitMode == .wheelGrid, !gridFreeMode {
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

                var backlogH = 0.0
                var backlogV = 0.0
                if gestureEmitMode == .wheelGrid {
                    addGridPending(upInput.0, upInput.1)
                    if gridFreeMode {
                        backlogH = gridPacer.pendingHorizontal
                        backlogV = gridPacer.pendingVertical
                    } else if let axis = gridSelectedAxis {
                        if axis == .horizontal {
                            backlogH = gridPacer.pendingHorizontal
                        } else {
                            backlogV = gridPacer.pendingVertical
                        }
                    }
                    // 拖动积压折算进初速，清空队列；动量阶段不再走队列/限速。
                    gridPacer = GridPacer()
                } else {
                    postPanActions(actions)
                    recordGestureEmission(actions)
                }

                var horizontalVelocity = releaseVelocity.horizontal / 1000.0
                var verticalVelocity = releaseVelocity.vertical / 1000.0
                if gestureEmitMode == .wheelGrid {
                    horizontalVelocity = MomentumStart.initialVelocity(
                        releasePtPerMs: horizontalVelocity,
                        backlogPoints: backlogH,
                        frameInterval: gridPacer.interval)
                    verticalVelocity = MomentumStart.initialVelocity(
                        releasePtPerMs: verticalVelocity,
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
                }

                var started = false
                horizontalAxis.remainder = 0
                horizontalAxis.momentumBegun = false
                if horizontalAxis.engine.start(velocity: horizontalVelocity,
                                               axis: .horizontal,
                                               timestamp: timestamp) {
                    started = true
                }
                verticalAxis.remainder = 0
                verticalAxis.momentumBegun = false
                if verticalAxis.engine.start(velocity: verticalVelocity,
                                             axis: .vertical,
                                             timestamp: timestamp) {
                    started = true
                }
                if gestureEmitMode == .wheelGrid {
                    // 让动量首帧也从完整的 8ms 开始，避免首帧 dt 过短破坏单调性。
                    stopGridTimer()
                    if started { startGridTimer() }
                } else if started {
                    startStepTimer()
                }
                return nil
            }

        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            guard panMachine.isActive,
                  button == panMachine.config.buttonNumber else {
                DebugPan.log("pass drag button=\(button) (active=\(panMachine.isActive))")
                return Unmanaged.passUnretained(event)
            }
            if DebugPan.enabled {
                let previous = debugLastPoint ?? point
                DebugPan.log(String(format: "drag dx=%.1f dy=%.1f point=(%.1f,%.1f) raw=(%.1f,%.1f)",
                                    point.x - previous.x, point.y - previous.y,
                                    point.x, point.y, raw.width, raw.height))
                debugLastPoint = point
            }
            let input = internalGridDelta(raw)
            gestureInputHorizontal += input.0
            gestureInputVertical += input.1
            let actions = panMachine.mouseMoved(to: point,
                                                rawDelta: raw,
                                                timestamp: timestamp)
            if gestureEmitMode == .wheelGrid {
                syncGridAxisPolicy(reason: "pan-lock",
                                   incomingHorizontal: input.0,
                                   incomingVertical: input.1)
                addGridPending(input.0, input.1)
            } else {
                postPanActions(actions)
                recordGestureEmission(actions)
            }
            return nil

        case .mouseMoved:
            scheduleHoverPrewarm(point: point)
            guard panMachine.isActive else { return Unmanaged.passUnretained(event) }
            if DebugPan.enabled {
                let previous = debugLastPoint ?? point
                DebugPan.log(String(format: "move dx=%.1f dy=%.1f point=(%.1f,%.1f) raw=(%.1f,%.1f)",
                                    point.x - previous.x, point.y - previous.y,
                                    point.x, point.y, raw.width, raw.height))
                debugLastPoint = point
            }
            let input = internalGridDelta(raw)
            gestureInputHorizontal += input.0
            gestureInputVertical += input.1
            let actions = panMachine.mouseMoved(to: point,
                                                rawDelta: raw,
                                                timestamp: timestamp)
            if gestureEmitMode == .wheelGrid {
                syncGridAxisPolicy(reason: "pan-lock",
                                   incomingHorizontal: input.0,
                                   incomingVertical: input.1)
                addGridPending(input.0, input.1)
            } else {
                postPanActions(actions)
                recordGestureEmission(actions)
            }
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: 惯性驱动

    private func startStepTimer() {
        guard stepTimer == nil,
              verticalAxis.engine.active || horizontalAxis.engine.active else { return }
        // 定时器只决定发事件的节奏；物理 dt 用真实时间，60/120/240Hz 轨迹一致。
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.stepTimerFired()
        }
        timer.tolerance = 0.001
        RunLoop.main.add(timer, forMode: .common)
        stepTimer = timer
    }

    private func stopStepTimer() {
        stepTimer?.invalidate()
        stepTimer = nil
    }

    private func stepTimerFired() {
        let now = CACurrentMediaTime()
        stepAxis(&verticalAxis, axis: .vertical, now: now)
        stepAxis(&horizontalAxis, axis: .horizontal, now: now)
        if !verticalAxis.engine.active && !horizontalAxis.engine.active {
            stopStepTimer()
        }
    }

    private func stepAxis(_ runtime: inout AxisRuntime,
                          axis: ScrollAxis,
                          now: TimeInterval) {
        guard let frame = runtime.engine.step(now: now) else { return }
        let pixels = accumulatePixels(frame.delta, into: &runtime.remainder)

        if !runtime.momentumBegun {
            if pixels == 0 {
                if frame.isFinal {
                    // 速度低到一个像素都凑不出来；不发空手势。
                    runtime.remainder = 0
                }
                return
            }
            runtime.momentumBegun = true
            postMomentum(axis: axis, deltaPoints: pixels, phase: .began)
        } else if MomentumGate.shouldPost(pixels: pixels, phase: .changed, begun: true) {
            postMomentum(axis: axis, deltaPoints: pixels, phase: .changed)
        }

        if frame.isFinal {
            runtime.remainder = 0
            if MomentumGate.shouldPost(pixels: 0, phase: .ended,
                                       begun: runtime.momentumBegun) {
                postMomentum(axis: axis, deltaPoints: 0, phase: .ended)
            }
            runtime.momentumBegun = false
        }
    }

    private func accumulatePixels(_ delta: Double, into remainder: inout Double) -> Int {
        remainder += delta
        let whole = remainder.rounded(.towardZero)
        remainder -= whole
        return Int(whole)
    }

    private func accumulatePanPixels(_ delta: Double, axis: ScrollAxis) -> Int {
        switch axis {
        case .horizontal:
            panHorizontalRemainder += delta
            let whole = panHorizontalRemainder.rounded(.towardZero)
            panHorizontalRemainder -= whole
            return Int(whole)
        case .vertical:
            panVerticalRemainder += delta
            let whole = panVerticalRemainder.rounded(.towardZero)
            panVerticalRemainder -= whole
            return Int(whole)
        }
    }

    private func resetPanRemainder(_ axis: ScrollAxis) {
        switch axis {
        case .horizontal: panHorizontalRemainder = 0
        case .vertical: panVerticalRemainder = 0
        }
    }

    private func internalGridDelta(_ raw: CGSize) -> (Double, Double) {
        let c = panMachine.config
        return (Double(raw.width) * c.sensitivity * c.horizontalSign,
                Double(raw.height) * c.sensitivity * c.verticalSign)
    }

    private func recordGestureEmission(_ actions: [PanMachine.Action]) {
        for action in actions {
            // Ended 的 delta 为 0；began/changed 才代表位移。
            if case .scroll(let axis, let delta, let phase) = action, phase != .ended {
                if axis == .horizontal { gestureEmittedHorizontal += delta }
                else { gestureEmittedVertical += delta }
            }
        }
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
            DebugPan.log(String(format: "first action after %.2fms (probe not waited) mode=wheelGrid",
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

    private func switchGestureToGrid() {
        let unemittedH = gestureInputHorizontal - gestureEmittedHorizontal
        let unemittedV = gestureInputVertical - gestureEmittedVertical
        // 先收尾旧 gesture 序列，避免 Chromium 收到一个未结束的 began。
        if panMachine.hasBegunHorizontal {
            postGesture(axis: .horizontal, deltaPoints: 0, phase: .ended)
        }
        if panMachine.hasBegunVertical {
            postGesture(axis: .vertical, deltaPoints: 0, phase: .ended)
        }
        DebugPan.log(String(format: "switch gesture→wheelGrid unemitted=(%.2f,%.2f)",
                            unemittedH, unemittedV))
        gridPacer = GridPacer()
        gridFreeMode = false
        gridSelectedAxis = nil
        syncGridAxisPolicy(reason: "switch",
                           incomingHorizontal: unemittedH,
                           incomingVertical: unemittedV)
        addGridPending(unemittedH, unemittedV)
        startGridTimer()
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
            DebugPan.log(String(format: "emit wheelGrid mode=%@ axis=%@ delta=%.3f continuous=%lld point1=%lld point2=%lld fixed1=%lld fixed2=%lld scrollPhase=%lld momentumPhase=%lld dt=%.2fms",
                                gestureEmitMode.rawValue,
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
        event.post(tap: .cghidEventTap)
    }

    private func postMomentum(axis: ScrollAxis,
                              deltaPoints: Int,
                              phase: MomentumPhase) {
        if gestureEmitMode == .wheelGrid {
            if deltaPoints != 0 {
                postWheelGrid(axis: axis, deltaPoints: Double(deltaPoints))
            }
            return
        }
        guard let event = SyntheticScroll.momentumEvent(axis: axis,
                                                        deltaPoints: deltaPoints,
                                                        phase: phase) else {
            DebugPan.log("emit momentum FAILED axis=\(axis) internal=\(deltaPoints) phase=\(phase)")
            return
        }
        if DebugPan.enabled {
            let dt = takeEmitInterval()
            DebugPan.log(String(format: "emit momentum mode=%@ axis=%@ internal=%d phase=%d point1=%lld point2=%lld fixed1=%lld fixed2=%lld continuous=%lld scrollPhase=%lld momentumPhase=%lld dt=%.2fms",
                                gestureEmitMode.rawValue,
                                axis == .horizontal ? "horizontal" : "vertical",
                                deltaPoints, phase.rawValue,
                                event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
                                event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2),
                                event.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1),
                                event.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis2),
                                event.getIntegerValueField(.scrollWheelEventIsContinuous),
                                event.getIntegerValueField(.scrollWheelEventScrollPhase),
                                event.getIntegerValueField(.scrollWheelEventMomentumPhase),
                                dt))
        }
        syntheticPostCount += 1
        event.post(tap: .cghidEventTap)
    }

    private func postGesture(axis: ScrollAxis,
                             deltaPoints: Int,
                             phase: GesturePhase) {
        guard let event = SyntheticScroll.gestureEvent(axis: axis,
                                                       deltaPoints: deltaPoints,
                                                       phase: phase) else {
            DebugPan.log("emit gesture FAILED axis=\(axis) internal=\(deltaPoints) phase=\(phase)")
            return
        }
        if DebugPan.enabled {
            let dt = takeEmitInterval()
            DebugPan.log(String(format: "emit gesture mode=%@ axis=%@ internal=%d phase=%d point1=%lld point2=%lld fixed1=%lld fixed2=%lld continuous=%lld scrollPhase=%lld momentumPhase=%lld dt=%.2fms",
                                gestureEmitMode.rawValue,
                                axis == .horizontal ? "horizontal" : "vertical",
                                deltaPoints, phase.rawValue,
                                event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
                                event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2),
                                event.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1),
                                event.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis2),
                                event.getIntegerValueField(.scrollWheelEventIsContinuous),
                                event.getIntegerValueField(.scrollWheelEventScrollPhase),
                                event.getIntegerValueField(.scrollWheelEventMomentumPhase),
                                dt))
        }
        syntheticPostCount += 1
        event.post(tap: .cghidEventTap)
    }

    private func postPanActions(_ actions: [PanMachine.Action]) {
        if DebugPan.enabled, !firstActionReported, !actions.isEmpty,
           let start = gestureStartTime {
            firstActionReported = true
            DebugPan.log(String(format: "first action after %.2fms (probe not waited) mode=%@",
                                (CACurrentMediaTime() - start) * 1000,
                                gestureEmitMode.rawValue))
        }
        if DebugPan.enabled {
            let hasEnded = actions.contains {
                if case .scroll(_, _, .ended) = $0 { return true }
                return false
            }
            let hasBegan = actions.contains {
                if case .scroll(_, _, .began) = $0 { return true }
                return false
            }
            if hasEnded && hasBegan {
                DebugPan.log("rebuild-sequence mode=\(gestureEmitMode.rawValue)")
            }
        }

        for action in actions {
            switch action {
            case .scroll(let axis, let delta, let phase):
                if phase == .ended {
                    if DebugPan.enabled {
                        DebugPan.log("action mode=\(gestureEmitMode.rawValue) axis=\(axis) delta=\(delta) phase=ended")
                    }
                    resetPanRemainder(axis)
                    if gestureEmitMode == .gesture {
                        postGesture(axis: axis, deltaPoints: 0, phase: .ended)
                    }
                    continue
                }
                let pixels = accumulatePanPixels(delta, axis: axis)
                if DebugPan.enabled {
                    DebugPan.log("action mode=\(gestureEmitMode.rawValue) axis=\(axis) delta=\(delta) phase=\(phase) pixels=\(pixels)")
                }
                if phase == .changed && pixels == 0 {
                    if DebugPan.enabled {
                        DebugPan.log("skip zero-pixel changed axis=\(axis)")
                    }
                    continue
                }
                if gestureEmitMode == .wheelGrid {
                    if pixels != 0 {
                        postWheelGrid(axis: axis, deltaPoints: Double(pixels))
                    }
                } else {
                    postGesture(axis: axis, deltaPoints: pixels, phase: phase)
                }
            }
        }
    }

    private func replayTriggerClick(down: CGEvent, up: CGEvent) {
        DebugPan.log("replay trigger click")
        guard let downCopy = down.copy(),
              let upCopy = up.copy() else { return }
        SyntheticScroll.markForReplay(downCopy)
        SyntheticScroll.markForReplay(upCopy)
        replayGuardUntil = CFAbsoluteTimeGetCurrent() + 0.3
        syntheticPostCount += 1
        downCopy.post(tap: .cghidEventTap)
        // 给目标 App 一点时间处理 down/up，太密时个别 App 会吞掉点击。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            self?.syntheticPostCount += 1
            upCopy.post(tap: .cghidEventTap)
        }
    }

    private func cancelPan() {
        if DebugPan.enabled, panMachine.isActive { DebugPan.log("cancelPan") }
        setPanActiveForPrewarm(false)
        panDownEvent = nil
        panHorizontalRemainder = 0
        panVerticalRemainder = 0
        postPanActions(panMachine.cancel())
    }

    private func stopAxis(_ runtime: inout AxisRuntime, axis: ScrollAxis) {
        let wasActive = runtime.engine.active
        runtime.engine.cancel()
        runtime.remainder = 0
        if wasActive && runtime.momentumBegun && gestureEmitMode == .gesture {
            postMomentum(axis: axis, deltaPoints: 0, phase: .ended)
        }
        runtime.momentumBegun = false
    }

    /// 立刻停下两轴，并给目标 App 各补一个 momentum ended。
    private func stopAllInertia() {
        stopStepTimer()
        stopGridTimer()
        stopAxis(&verticalAxis, axis: .vertical)
        stopAxis(&horizontalAxis, axis: .horizontal)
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
         .mouseMoved:
        return delegate.handle(event: event)
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        delegate.reenableTapAfterSystemDisable()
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
    private static let fastRate = InertiaConfig.fastRate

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
        testPresetDecay(&harness)
        testSystemNaturalSetting(&harness)
        testTwoAxisIndependence(&harness)
        testSyntheticEvent(&harness)
        testPanButtonMigration(&harness)
        testButtonCapture(&harness)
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
        testWheelGrid(&harness)
        testPrewarm(&harness)
        testSequenceRebuild(&harness)
        testPanCancelAndReverse(&harness)
        printGlideTable()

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
        print("\n[迁移] 平移按键")
        let legacy = PanButtonMigration.resolve(storedPan: nil, legacyBack: 8)
        harness.check(legacy.button == 8 && legacy.needsWrite,
                      "无新键 + 旧 backButtonNumber=8 → 沿用并写新键")
        let stored = PanButtonMigration.resolve(storedPan: 2, legacyBack: 8)
        harness.check(stored.button == 2 && !stored.needsWrite,
                      "新键已存在 → 优先新键，不覆盖")
        let fresh = PanButtonMigration.resolve(storedPan: nil, legacyBack: nil)
        harness.check(fresh.button == 3 && !fresh.needsWrite,
                      "都没有 → 默认后退键 3")
        let clamped = PanButtonMigration.resolve(storedPan: nil, legacyBack: 40)
        harness.check(clamped.button == 31 && clamped.needsWrite,
                      "旧值超出 0–31 → clamp 到 31")
    }

    private static func testButtonCapture(_ harness: inout Harness) {
        print("\n[学习] 捕获任意按键")
        var capture = ButtonCapture()
        capture.begin()
        harness.check(capture.isCapturing, "进入捕获")
        harness.check(capture.offerDown(button: 8), "捕获 buttonNumber=8 的按下")
        harness.check(capture.awaitingUp == 8, "记录为 8")
        harness.check(!capture.offerDown(button: 3), "捕获后不再重复捕获")
        harness.check(capture.offerUp(button: 8), "吞掉 8 的松开")
        harness.check(capture.awaitingUp == nil, "捕获会话收尾")

        var invalid = ButtonCapture()
        invalid.begin()
        harness.check(!invalid.offerDown(button: 32), "32 超出 0–31，不捕获")
        harness.check(invalid.isCapturing, "非法键后仍在等待")
        var left = ButtonCapture()
        left.begin()
        harness.check(left.offerDown(button: 0) && left.offerUp(button: 0),
                      "左键 0 也能捕获")
    }

    private static func testPanTriggerButtons(_ harness: inout Harness) {
        print("\n[触发键] 2 / 3 / 8")
        for trigger: Int64 in [2, 3, 8] {
            var engaged = PanMachine(config: PanConfig(buttonNumber: trigger))
            harness.check(engaged.mouseDown(button: trigger,
                                            at: point(100, 100),
                                            timestamp: 1000) == .engaged,
                          "触发键 \(trigger) 进入平移")
            var other = PanMachine(config: PanConfig(buttonNumber: trigger))
            harness.check(other.mouseDown(button: 4,
                                          at: point(100, 100),
                                          timestamp: 1000) == .ignored,
                          "非触发键 4 不进平移（触发=\(trigger)）")
        }

        var replay = PanMachine(config: PanConfig(buttonNumber: 8))
        _ = replay.mouseDown(button: 8, at: point(100, 100), timestamp: 1000)
        _ = replay.mouseMoved(to: point(101, 100), timestamp: 1000.10)
        let up = replay.mouseUp(button: 8, at: point(101, 100), timestamp: 1000.15)
        harness.check(up == .replay, "触发键 8 短按也 replay")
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
        harness.check(frames.first?.phase == .began, "首帧 momentum phase = began")
        harness.check(frames.dropFirst().allSatisfy { $0.phase == .changed },
                      "后续帧 momentum phase = changed")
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

    private static func testPresetDecay(_ harness: inout Harness) {
        print("\n[4] 预设衰减：0.990 比 0.998 更快")
        var standard = engine(rate: standardRate)
        var fast = engine(rate: fastRate)
        _ = standard.start(velocity: 2, axis: .vertical, timestamp: 0)
        _ = fast.start(velocity: 2, axis: .vertical, timestamp: 0)
        let standardFrame = standard.step(now: 0.3)!
        let fastFrame = fast.step(now: 0.3)!

        let standardVelocity = 2 * pow(standardRate, 300)
        let fastVelocity = 2 * pow(fastRate, 300)
        harness.check(fast.velocity < standard.velocity,
                      "同一时刻快速档剩余速度更低",
                      "standard=\(standard.velocity) fast=\(fast.velocity)")
        harness.check(abs(fastFrame.delta) < abs(standardFrame.delta),
                      "快速档 300ms 位移更短")
        harness.check(abs(standard.velocity - standardVelocity) < 1e-12 &&
                      abs(fast.velocity - fastVelocity) < 1e-12,
                      "剩余速度符合 rate^t 解析式")
        print(String(format: "     300ms 后剩余速度: 标准 %.4f / 快速 %.4f pt/ms",
                     standard.velocity, fast.velocity))
    }

    private static func printGlideTable() {
        print("\n[参考表] 平移惯性：到 0.005 pt/ms 停止的总滑行")
        for (label, rate) in [("标准", standardRate), ("快速", fastRate)] {
            let config = InertiaConfig(decelerationRate: rate)
            let distance = InertiaEngine.analyticStopDistance(v0: 2, config: config)
            let time = InertiaEngine.analyticStopTimeMs(v0: 2, config: config)
            print(String(format: "     %@ %.3f/ms, v0=2.000 pt/ms → %.1f pt / %.2f s",
                         label, rate, distance, time / 1000))
        }
    }

    private static func testSyntheticEvent(_ harness: inout Harness) {
        print("\n[6] 合成事件字段 / 轴 / 自识别标记")
        guard let vertical = SyntheticScroll.momentumEvent(axis: .vertical,
                                                            deltaPoints: 12,
                                                            phase: .changed),
              let horizontal = SyntheticScroll.momentumEvent(axis: .horizontal,
                                                             deltaPoints: 12,
                                                             phase: .began),
              let gesture = SyntheticScroll.gestureEvent(axis: .horizontal,
                                                         deltaPoints: 12,
                                                         phase: .changed) else {
            harness.check(false, "能创建合成 CGEvent")
            return
        }

        harness.check(vertical.getIntegerValueField(.scrollWheelEventIsContinuous) == 1,
                      "isContinuous = 1（按触控板处理）")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 12,
                      "垂直 pointDeltaAxis1 = 像素位移")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1) ==
                      Int64(12) * 65536 / 10,
                      "垂直 fixedPtDeltaAxis1 = point*65536/10")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 1,
                      "垂直整数行 = point/10")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventScrollPhase) == 0,
                      "惯性事件的 scrollPhase = 0")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventMomentumPhase) ==
                      MomentumPhase.changed.rawValue,
                      "垂直 momentumPhase 正确")

        harness.check(horizontal.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == -12,
                      "内部向右 +12 → axis2 = -12（CG 正方向向左）")
        harness.check(horizontal.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis2) ==
                      Int64(-12) * 65536 / 10,
                      "水平 fixedPtDeltaAxis2 = point*65536/10")
        harness.check(horizontal.getIntegerValueField(.scrollWheelEventDeltaAxis2) == -1,
                      "水平整数行 = point/10")
        harness.check(horizontal.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 0,
                      "水平事件不污染 axis1")
        harness.check(horizontal.getIntegerValueField(.scrollWheelEventMomentumPhase) ==
                      MomentumPhase.began.rawValue,
                      "水平惯性 began")

        harness.check(gesture.getIntegerValueField(.scrollWheelEventScrollPhase) ==
                      GesturePhase.changed.rawValue,
                      "侧键平移手势用 scrollPhase")
        harness.check(gesture.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0,
                      "侧键平移不混入 momentumPhase")
        harness.check(SyntheticScroll.isMine(gesture), "自识别标记命中")
        harness.check(!SyntheticScroll.isMine(CGEvent(source: nil)!),
                      "普通空事件不会被误认")

        let endedGesture = SyntheticScroll.gestureEvent(axis: .horizontal,
                                                        deltaPoints: 0,
                                                        phase: .ended)
        harness.check(endedGesture?.getIntegerValueField(.scrollWheelEventScrollPhase) ==
                      GesturePhase.ended.rawValue,
                      "手势 ended phase 正确")

        let replay = CGEvent(source: nil)!
        SyntheticScroll.markForReplay(replay)
        harness.check(SyntheticScroll.isMine(replay), "重放的触发键点击可被自己识别")

        // <10pt 帧：line=0，但 point 后写仍保住 3px。
        if let small = SyntheticScroll.gestureEvent(axis: .vertical,
                                                     deltaPoints: 3,
                                                     phase: .changed) {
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
        guard let event = SyntheticScroll.gestureEvent(axis: axis,
                                                        deltaPoints: Int(delta),
                                                        phase: .began) else {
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
        harness.check(verticalFrames.first?.phase == .began &&
                      horizontalFrames.first?.phase == .began,
                      "两轴各自 began")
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

        var doubled = PanMachine(config: PanConfig(sensitivity: 2.0,
                                                    invert: false,
                                                    naturalScrolling: true,
                                                    axisLock: .free))
        _ = doubled.mouseDown(button: 3, at: point(100, 100), timestamp: 1000)
        let doubledMove = doubled.mouseMoved(to: point(110, 90), timestamp: 1000.02)
        let doubledH = axisAction(doubledMove, axis: .horizontal)?.delta ?? 0
        let doubledV = axisAction(doubledMove, axis: .vertical)?.delta ?? 0
        harness.check(doubledH == -20 && doubledV == -20,
                      "灵敏度 2×：两轴位移严格加倍",
                      "\(doubledMove)")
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
        harness.check(horizontalFrames.first?.phase == .began &&
                      verticalFrames.first?.phase == .began,
                      "两轴惯性各自 began")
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

        // 0/1px 拦截：changed 0 不发；ended 在 begun 时发一次。
        harness.check(!MomentumGate.shouldPost(pixels: 0, phase: .changed, begun: true),
                      "momentum 0 delta changed 不发")
        harness.check(MomentumGate.shouldPost(pixels: 0, phase: .ended, begun: true),
                      "momentum 低于阈值补一次 ended")
        harness.check(!MomentumGate.shouldPost(pixels: 0, phase: .ended, begun: false),
                      "未开始序列不补空 ended")
        harness.check(MomentumGate.shouldPost(pixels: 1, phase: .changed, begun: true),
                      ">=1px 的 momentum 正常")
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

        let probes: [ScrollProbeResult] = [.none, .rangeUnknown, .both,
                                           .horizontalOnly, .verticalOnly]
        harness.check(probes.allSatisfy {
                          PassthroughMode.automatic.resolve(probe: $0) == .wheelGrid
                      } && PassthroughMode.automatic.resolve(probe: nil) == .wheelGrid,
                      "自动：所有 probe（含 none）→ 无相位滚轮格")
        harness.check(probes.allSatisfy {
                          PassthroughMode.gesture.resolve(probe: $0) == .gesture
                      },
                      "相位开关（手势模式）：所有 probe 保持相位流")
        harness.check(probes.allSatisfy {
                          PassthroughMode.wheelGrid.resolve(probe: $0) == .wheelGrid
                      },
                      "强制滚轮格：所有 probe 无相位")

        // 相位模式行为保持：began 有 scrollPhase，changed 有 momentumPhase。
        if let phased = SyntheticScroll.gestureEvent(axis: .vertical,
                                                      deltaPoints: 12,
                                                      phase: .began),
           let momentum = SyntheticScroll.momentumEvent(axis: .vertical,
                                                         deltaPoints: 12,
                                                         phase: .changed) {
            harness.check(phased.getIntegerValueField(.scrollWheelEventScrollPhase) == 1 &&
                          phased.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0,
                          "相位开关：gesture began 仍带 phase=1")
            harness.check(momentum.getIntegerValueField(.scrollWheelEventMomentumPhase) == 2 &&
                          momentum.getIntegerValueField(.scrollWheelEventScrollPhase) == 0,
                          "相位开关：momentum changed 仍带 phase=2")
        }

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
