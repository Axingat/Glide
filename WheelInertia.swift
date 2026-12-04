//
//  WheelInertia.swift
//  普通鼠标滚轮 → 触控板式惯性滑动
//
//  MIT License. See LICENSE.
//

import AppKit
import ApplicationServices
import CoreGraphics

// MARK: - 物理模型（无 GUI、无权限，可直接自检）

enum ScrollAxis {
    case vertical
    case horizontal
}

/// 手指/按住拖动阶段的 scroll phase。值与 CGScrollPhase 一致。
enum GesturePhase: Int64 {
    case began = 1
    case changed = 2
    case ended = 4
}

/// 惯性参数。速度单位统一为「点/秒」，时间单位秒。
struct InertiaConfig {
    var speedMultiplier: Double
    var decay: Double
    var stopThreshold: Double
    var frameInterval: Double

    static let speedRange = 0.5...3.0
    static let decayRange = 0.85...0.98
    static let thresholdRange = 1.0...200.0

    init(speedMultiplier: Double = 1.0,
         decay: Double = 0.94,
         stopThreshold: Double = 10.0,
         frameInterval: Double = 1.0 / 120.0) {
        self.speedMultiplier = speedMultiplier
        self.decay = decay
        self.stopThreshold = stopThreshold
        self.frameInterval = frameInterval
    }

    /// 防御性收敛，菜单和 UserDefaults 的任何值都不会把物理弄坏。
    func sanitized() -> InertiaConfig {
        var c = self
        c.speedMultiplier = min(max(c.speedMultiplier, Self.speedRange.lowerBound),
                                Self.speedRange.upperBound)
        c.decay = min(max(c.decay, Self.decayRange.lowerBound),
                      Self.decayRange.upperBound)
        c.stopThreshold = min(max(c.stopThreshold, Self.thresholdRange.lowerBound),
                              Self.thresholdRange.upperBound)
        c.frameInterval = min(max(c.frameInterval, 1.0 / 1000.0), 0.1)
        return c
    }
}

/// 动量阶段。值与 CGMomentumScrollPhase 一致。
enum MomentumPhase: Int64 {
    case began = 1
    case changed = 2
    case ended = 3
}

struct InertiaFrame {
    let delta: Double          // 本帧应滚动的点数（水平轴内部以「向右为正」）
    let axis: ScrollAxis       // 本帧作用的轴
    let phase: MomentumPhase   // 本帧建议的 momentum phase
    let isFinal: Bool          // 本帧之后需要补一个 ended
}

/// 纯逻辑积分器：不碰 CGEvent、不碰 Timer，自检直接驱动它。
struct InertiaEngine {
    /// 一个「滚轮格」在 1× 速度下对应的初始速度（点/秒）。
    static let impulsePerUnit: Double = 500.0
    /// 连续同向滚轮事件在这个间隔内会叠加冲量（像真的甩了一下）。
    static let continuationWindow: TimeInterval = 0.14
    /// 速度硬上限，避免疯狂滚轮把事件量顶爆。
    static let maxVelocity: Double = 4000.0

    enum PhysicalOutcome {
        case ignored
        case started
        case continued
        case restarted   // 原来有惯性，但方向变了或间隔太久：需要先发 ended
    }

    var config: InertiaConfig
    private(set) var velocity: Double = 0
    private(set) var active = false
    private(set) var axis: ScrollAxis = .vertical
    private(set) var frameIndex = 0
    private(set) var lastPhysicalTimestamp: TimeInterval?

    init(config: InertiaConfig) {
        self.config = config.sanitized()
    }

    /// 物理滚轮事件：取方向、量级、时间戳，立即接管当前惯性。
    mutating func physical(deltaUnits: Double, timestamp: TimeInterval) -> PhysicalOutcome {
        guard deltaUnits.isFinite, deltaUnits != 0 else { return .ignored }

        let direction: Double = deltaUnits > 0 ? 1 : -1
        let magnitude = min(abs(deltaUnits) * Self.impulsePerUnit * config.speedMultiplier,
                            Self.maxVelocity)
        let wasActive = active
        let sameDirection = wasActive && axis == .vertical &&
            (velocity > 0 ? 1.0 : -1.0) == direction
        let gap: TimeInterval
        if let last = lastPhysicalTimestamp {
            gap = timestamp - last
        } else {
            gap = .infinity
        }
        let continuing = sameDirection && gap >= 0 && gap <= Self.continuationWindow

        if continuing {
            velocity = direction * min(abs(velocity) + magnitude, Self.maxVelocity)
        } else {
            velocity = direction * magnitude
            axis = .vertical
            frameIndex = 0
        }
        lastPhysicalTimestamp = timestamp
        active = true

        if continuing { return .continued }
        return wasActive ? .restarted : .started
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
        velocity = min(max(newVelocity, -Self.maxVelocity), Self.maxVelocity)
        active = true
        frameIndex = 0
        lastPhysicalTimestamp = timestamp
        return true
    }

    /// 推进一帧。调用方按 config.frameInterval 驱动。
    mutating func step() -> InertiaFrame? {
        guard active else { return nil }

        let delta = velocity * config.frameInterval
        let phase: MomentumPhase = frameIndex == 0 ? .began : .changed
        frameIndex += 1

        velocity *= config.decay
        if abs(velocity) < config.stopThreshold {
            velocity = 0
            active = false
            return InertiaFrame(delta: delta, axis: axis, phase: phase, isFinal: true)
        }
        return InertiaFrame(delta: delta, axis: axis, phase: phase, isFinal: false)
    }

    /// 立即取消。返回取消前是否真的有惯性在跑。
    @discardableResult
    mutating func cancel() -> Bool {
        let wasActive = active
        velocity = 0
        active = false
        frameIndex = 0
        lastPhysicalTimestamp = nil
        return wasActive
    }

    /// 物理鼠标事件 delta → 统一的「滚轮格」量级。
    /// 非连续事件优先用行增量；像素/定点字段只作兜底。
    static func wheelUnits(lineDelta: Int64, pointDelta: Int64, fixedDelta: Double) -> Double {
        if lineDelta != 0 { return Double(lineDelta) }
        if pointDelta != 0 { return Double(pointDelta) / 10.0 }
        if abs(fixedDelta) > 0.0001 { return fixedDelta }
        return 0
    }
}

// MARK: - 侧键平移状态机（纯逻辑，可自检）

/// 侧键平移参数。横向位移在内部统一为「向右为正」，发 CGEvent 时再转 axis2 符号。
struct PanConfig {
    var enabled: Bool
    var backButtonNumber: Int64
    var sensitivity: Double          // 鼠标移动 1 点 → 横向滚动多少点
    var reverse: Bool
    var clickDistanceThreshold: Double
    var clickDurationThreshold: TimeInterval
    var releaseVelocityThreshold: Double
    var velocityWindow: TimeInterval
    var maxVelocity: Double

    static let sensitivityRange = 0.5...3.0

    init(enabled: Bool = true,
         backButtonNumber: Int64 = 3,
         sensitivity: Double = 1.25,
         reverse: Bool = false,
         clickDistanceThreshold: Double = 3.0,
         clickDurationThreshold: TimeInterval = 0.25,
         releaseVelocityThreshold: Double = 40.0,
         velocityWindow: TimeInterval = 0.08,
         maxVelocity: Double = 4000.0) {
        self.enabled = enabled
        self.backButtonNumber = backButtonNumber
        self.sensitivity = sensitivity
        self.reverse = reverse
        self.clickDistanceThreshold = clickDistanceThreshold
        self.clickDurationThreshold = clickDurationThreshold
        self.releaseVelocityThreshold = releaseVelocityThreshold
        self.velocityWindow = velocityWindow
        self.maxVelocity = maxVelocity
    }

    func sanitized() -> PanConfig {
        var c = self
        c.backButtonNumber = max(1, c.backButtonNumber)
        c.sensitivity = min(max(c.sensitivity, Self.sensitivityRange.lowerBound),
                            Self.sensitivityRange.upperBound)
        c.clickDistanceThreshold = max(0.5, c.clickDistanceThreshold)
        c.clickDurationThreshold = max(0.01, c.clickDurationThreshold)
        c.releaseVelocityThreshold = max(0, c.releaseVelocityThreshold)
        c.velocityWindow = min(max(c.velocityWindow, 0.02), 0.5)
        c.maxVelocity = max(100, c.maxVelocity)
        return c
    }

    /// 内部横向位移「向右为正」；CGEvent 的 axis2 正方向是向左，发给系统时再取反。
    var scale: Double {
        (reverse ? -1.0 : 1.0) * sensitivity
    }
}

struct PanMachine {
    enum Action: Equatable {
        case scroll(delta: Double, phase: GesturePhase)
    }

    enum DownResult: Equatable {
        case ignored
        case engaged
    }

    enum UpResult: Equatable {
        case ignored
        case replay
        case finish(actions: [Action], releaseVelocity: Double)
    }

    var config: PanConfig
    private(set) var isActive = false
    private(set) var hasBegun = false
    private(set) var maxAbsX: Double = 0

    private var startX: Double = 0
    private var lastX: Double = 0
    private var startTime: TimeInterval = 0
    private var samples: [(time: TimeInterval, x: Double)] = []

    init(config: PanConfig) {
        self.config = config.sanitized()
    }

    mutating func mouseDown(button: Int64,
                            at point: CGPoint,
                            timestamp: TimeInterval) -> DownResult {
        guard config.enabled, button == config.backButtonNumber else { return .ignored }
        isActive = true
        hasBegun = false
        maxAbsX = 0
        startX = Double(point.x)
        lastX = startX
        startTime = timestamp
        samples = [(timestamp, startX)]
        return .engaged
    }

    mutating func mouseMoved(to point: CGPoint, timestamp: TimeInterval) -> [Action] {
        guard isActive, config.enabled else { return [] }
        let x = Double(point.x)
        let total = x - startX
        maxAbsX = max(maxAbsX, abs(total))
        appendSample(timestamp, x)

        if !hasBegun {
            guard maxAbsX >= config.clickDistanceThreshold else { return [] }
            hasBegun = true
            lastX = x
            return [.scroll(delta: total * config.scale, phase: .began)]
        }

        let dx = x - lastX
        lastX = x
        guard dx != 0 else { return [] }
        return [.scroll(delta: dx * config.scale, phase: .changed)]
    }

    mutating func mouseUp(button: Int64,
                          at point: CGPoint,
                          timestamp: TimeInterval) -> UpResult {
        guard isActive, config.enabled, button == config.backButtonNumber else {
            return .ignored
        }

        let x = Double(point.x)
        let duration = timestamp - startTime
        let total = x - startX
        maxAbsX = max(maxAbsX, abs(total))
        appendSample(timestamp, x)

        let isShortClick = maxAbsX < config.clickDistanceThreshold &&
            duration < config.clickDurationThreshold

        var actions: [Action] = []
        var releaseVelocity = 0.0

        if !isShortClick {
            if hasBegun {
                let dx = x - lastX
                lastX = x
                if dx != 0 {
                    actions.append(.scroll(delta: dx * config.scale, phase: .changed))
                }
                actions.append(.scroll(delta: 0, phase: .ended))
                releaseVelocity = sampledVelocity()
            } else if abs(total) >= config.clickDistanceThreshold {
                hasBegun = true
                lastX = x
                actions.append(.scroll(delta: total * config.scale, phase: .began))
                actions.append(.scroll(delta: 0, phase: .ended))
                releaseVelocity = sampledVelocity()
            } else {
                // 长按但几乎没有移动：按平移处理，发空的 began/ended，不后退。
                actions.append(.scroll(delta: 0, phase: .began))
                actions.append(.scroll(delta: 0, phase: .ended))
            }
        }

        reset()
        if isShortClick { return .replay }
        return .finish(actions: actions, releaseVelocity: releaseVelocity)
    }

    /// 取消当前平移；已经开始滚动的话补一个 ended。
    mutating func cancel() -> [Action] {
        guard isActive else { return [] }
        var actions: [Action] = []
        if hasBegun {
            actions.append(.scroll(delta: 0, phase: .ended))
        }
        reset()
        return actions
    }

    private mutating func appendSample(_ timestamp: TimeInterval, _ x: Double) {
        samples.append((timestamp, x))
        let cutoff = timestamp - config.velocityWindow
        while let first = samples.first, first.time < cutoff {
            samples.removeFirst()
        }
    }

    private func sampledVelocity() -> Double {
        guard let first = samples.first, let last = samples.last else { return 0 }
        let dt = last.time - first.time
        guard dt > 0.001 else { return 0 }
        let velocity = (last.x - first.x) / dt * config.scale
        return min(max(velocity, -config.maxVelocity), config.maxVelocity)
    }

    private mutating func reset() {
        isActive = false
        hasBegun = false
        maxAbsX = 0
        samples.removeAll(keepingCapacity: true)
    }
}

// MARK: - 合成事件

/// 只由本进程生成、带双标记的事件。
enum SyntheticScroll {
    static let magic: Int64 = 0x574845454C494E41          // "WHEELINA"
    static let ownerMarker: Int64 = 0x494E45525449414C    // "INERTIAL"
    static let maxPixelDelta = 2000
    private static let source = CGEventSource(stateID: .privateState)

    static func momentumEvent(axis: ScrollAxis,
                              deltaPoints: Int,
                              phase: MomentumPhase) -> CGEvent? {
        makeEvent(axis: axis,
                  deltaPoints: deltaPoints,
                  scrollPhase: 0,
                  momentumPhase: phase.rawValue)
    }

    static func gestureEvent(axis: ScrollAxis,
                             deltaPoints: Int,
                             phase: GesturePhase) -> CGEvent? {
        makeEvent(axis: axis,
                  deltaPoints: deltaPoints,
                  scrollPhase: phase.rawValue,
                  momentumPhase: 0)
    }

    private static func makeEvent(axis: ScrollAxis,
                                  deltaPoints: Int,
                                  scrollPhase: Int64,
                                  momentumPhase: Int64) -> CGEvent? {
        guard let source else { return nil }
        let clamped = max(min(deltaPoints, maxPixelDelta), -maxPixelDelta)
        // 内部水平轴「向右为正」；CG axis2 正方向是向左，所以这里取反。
        let fieldDelta = axis == .horizontal ? -clamped : clamped
        guard let event = CGEvent(scrollWheelEvent2Source: source,
                                  units: .pixel,
                                  wheelCount: 2,
                                  wheel1: 0,
                                  wheel2: 0,
                                  wheel3: 0) else { return nil }

        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: 0)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: 0)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: 0)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: 0)

        switch axis {
        case .vertical:
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1,
                                       value: Int64(fieldDelta))
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1,
                                      value: Double(fieldDelta))
        case .horizontal:
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2,
                                       value: Int64(fieldDelta))
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2,
                                      value: Double(fieldDelta))
        }

        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        mark(event)
        return event
    }

    /// 给重放的后退点击打标记，避免被自己的 tap 再当成侧键按下。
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

// MARK: - 菜单栏 App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Key {
        static let enabled = "enabled"
        static let speed = "speedMultiplier"
        static let decay = "decay"
        static let threshold = "stopThreshold"
        static let panSensitivity = "panSensitivity"
        static let panReverse = "panReverse"
        static let backButton = "backButtonNumber"
    }

    private static let speedChoices: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0]
    private static let decayChoices: [Double] = [0.85, 0.88, 0.90, 0.92, 0.94, 0.96, 0.98]
    private static let thresholdChoices: [Double] = [1, 5, 10, 20, 50, 100]
    private static let panSensitivityChoices: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]
    private static let backButtonChoices: [Int64] = [3, 4, 8]

    private let defaults = UserDefaults.standard
    private var engine = InertiaEngine(config: InertiaConfig())
    private var panMachine = PanMachine(config: PanConfig())

    private var enabled = true
    private var speed = 1.0
    private var decay = 0.94
    private var threshold = 10.0
    private var panSensitivity = 1.25
    private var panReverse = false
    private var backButtonNumber: Int64 = 3

    private var trusted = false
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var permissionTimer: Timer?
    private var stepTimer: Timer?

    private var pixelRemainder = 0.0
    private var panPixelRemainder = 0.0
    private var momentumBegun = false
    private var momentumAxis: ScrollAxis = .vertical
    private var panDownEvent: CGEvent?
    private var replayGuardUntil: CFAbsoluteTime = 0

    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var statusMenuItem: NSMenuItem!
    private var toggleMenuItem: NSMenuItem!
    private var speedMenu: NSMenu!
    private var decayMenu: NSMenu!
    private var thresholdMenu: NSMenu!
    private var backButtonMenu: NSMenu!
    private var panSensitivityMenu: NSMenu!
    private var panReverseItem: NSMenuItem!

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: [
            Key.enabled: true,
            Key.speed: 1.0,
            Key.decay: 0.94,
            Key.threshold: 10.0,
            Key.panSensitivity: 1.25,
            Key.panReverse: false,
            Key.backButton: 3,
        ])
        loadSettings()
        setupStatusItem()
        startPermissionPolling()
        refreshEnvironment(force: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelPan()
        stopInertia()
        destroyTap()
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    private func loadSettings() {
        enabled = defaults.bool(forKey: Key.enabled)
        let config = InertiaConfig(
            speedMultiplier: defaults.double(forKey: Key.speed),
            decay: defaults.double(forKey: Key.decay),
            stopThreshold: defaults.double(forKey: Key.threshold)
        ).sanitized()
        speed = config.speedMultiplier
        decay = config.decay
        threshold = config.stopThreshold
        engine.config = config

        let pan = PanConfig(
            enabled: enabled,
            backButtonNumber: Int64(defaults.integer(forKey: Key.backButton)),
            sensitivity: defaults.double(forKey: Key.panSensitivity),
            reverse: defaults.bool(forKey: Key.panReverse)
        ).sanitized()
        panSensitivity = pan.sensitivity
        panReverse = pan.reverse
        backButtonNumber = pan.backButtonNumber
        panMachine.config = pan
    }

    private func persistSettings() {
        defaults.set(enabled, forKey: Key.enabled)
        defaults.set(speed, forKey: Key.speed)
        defaults.set(decay, forKey: Key.decay)
        defaults.set(threshold, forKey: Key.threshold)
        defaults.set(panSensitivity, forKey: Key.panSensitivity)
        defaults.set(panReverse, forKey: Key.panReverse)
        defaults.set(Int(backButtonNumber), forKey: Key.backButton)
    }

    private func applyConfig() {
        engine.config = InertiaConfig(speedMultiplier: speed,
                                      decay: decay,
                                      stopThreshold: threshold,
                                      frameInterval: engine.config.frameInterval)
        panMachine.config = PanConfig(
            enabled: enabled,
            backButtonNumber: backButtonNumber,
            sensitivity: panSensitivity,
            reverse: panReverse
        ).sanitized()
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

        toggleMenuItem = NSMenuItem(title: "启用 Wheel Inertia",
                                    action: #selector(toggleEnabled),
                                    keyEquivalent: "")
        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)
        menu.addItem(.separator())

        let speedRoot = NSMenuItem(title: "速度倍率", action: nil, keyEquivalent: "")
        speedMenu = NSMenu(title: "速度倍率")
        for value in Self.speedChoices {
            speedMenu.addItem(choice(title: String(format: "%.2f×", value),
                                     action: #selector(pickSpeed(_:)),
                                     value: value))
        }
        speedRoot.submenu = speedMenu
        menu.addItem(speedRoot)

        let decayRoot = NSMenuItem(title: "衰减（每帧）", action: nil, keyEquivalent: "")
        decayMenu = NSMenu(title: "衰减")
        for value in Self.decayChoices {
            decayMenu.addItem(choice(title: String(format: "%.2f", value),
                                     action: #selector(pickDecay(_:)),
                                     value: value))
        }
        decayRoot.submenu = decayMenu
        menu.addItem(decayRoot)

        let thresholdRoot = NSMenuItem(title: "停止阈值", action: nil, keyEquivalent: "")
        thresholdMenu = NSMenu(title: "停止阈值")
        for value in Self.thresholdChoices {
            thresholdMenu.addItem(choice(title: String(format: "%.0f 点/秒", value),
                                         action: #selector(pickThreshold(_:)),
                                         value: value))
        }
        thresholdRoot.submenu = thresholdMenu
        menu.addItem(thresholdRoot)

        menu.addItem(.separator())
        let panHeader = NSMenuItem(title: "侧键横向平移（按住后退键）",
                                   action: nil,
                                   keyEquivalent: "")
        panHeader.isEnabled = false
        menu.addItem(panHeader)

        let backRoot = NSMenuItem(title: "后退键 buttonNumber",
                                  action: nil,
                                  keyEquivalent: "")
        backButtonMenu = NSMenu(title: "后退键 buttonNumber")
        for value in Self.backButtonChoices {
            backButtonMenu.addItem(intChoice(title: "\(value)",
                                             action: #selector(pickBackButton(_:)),
                                             value: value))
        }
        backRoot.submenu = backButtonMenu
        menu.addItem(backRoot)

        let panSensitivityRoot = NSMenuItem(title: "侧键灵敏度",
                                            action: nil,
                                            keyEquivalent: "")
        panSensitivityMenu = NSMenu(title: "侧键灵敏度")
        for value in Self.panSensitivityChoices {
            panSensitivityMenu.addItem(choice(title: String(format: "%.2f×", value),
                                              action: #selector(pickPanSensitivity(_:)),
                                              value: value))
        }
        panSensitivityRoot.submenu = panSensitivityMenu
        menu.addItem(panSensitivityRoot)

        panReverseItem = NSMenuItem(title: "侧键反向",
                                    action: #selector(togglePanReverse),
                                    keyEquivalent: "")
        panReverseItem.target = self
        menu.addItem(panReverseItem)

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
            tooltip = "Wheel Inertia — 惯性滚动已停用"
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
            tooltip = "Wheel Inertia — 惯性滚动已启用"
        }

        toggleMenuItem.state = enabled ? .on : .off
        mark(speedMenu, value: speed)
        mark(decayMenu, value: decay)
        mark(thresholdMenu, value: threshold)
        mark(panSensitivityMenu, value: panSensitivity)
        markInt(backButtonMenu, value: backButtonNumber)
        panReverseItem.state = panReverse ? .on : .off
        statusItem.button?.toolTip = tooltip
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
        updateMenu()
    }

    // MARK: 菜单动作

    @objc private func toggleEnabled() {
        enabled.toggle()
        defaults.set(enabled, forKey: Key.enabled)
        applyConfig()
        if enabled {
            refreshEnvironment(force: true)
        } else {
            cancelPan()
            stopInertia()
            destroyTap()
            updateMenu()
        }
    }

    @objc private func pickSpeed(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        speed = value
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func pickDecay(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        decay = value
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func pickThreshold(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        threshold = value
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func pickBackButton(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.int64Value else { return }
        cancelPan()
        backButtonNumber = value
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func pickPanSensitivity(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        panSensitivity = value
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func togglePanReverse() {
        panReverse.toggle()
        applyConfig()
        persistSettings()
        updateMenu()
    }

    @objc private func restoreDefaults() {
        cancelPan()
        enabled = true
        speed = 1.0
        decay = 0.94
        threshold = 10.0
        panSensitivity = 1.25
        panReverse = false
        backButtonNumber = 3
        applyConfig()
        persistSettings()
        stopInertia()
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
            cancelPan()
            stopInertia()
            if tap != nil { destroyTap() }
        } else if enabled {
            if tap == nil { createTap() }
        } else {
            cancelPan()
            stopInertia()
            if tap != nil { destroyTap() }
        }

        if trustChanged || force {
            updateMenu()
        }
    }

    private func createTap() {
        guard tap == nil, trusted, enabled else { return }

        let mask =
            (CGEventMask(1) << CGEventType.scrollWheel.rawValue) |
            (CGEventMask(1) << CGEventType.otherMouseDown.rawValue) |
            (CGEventMask(1) << CGEventType.otherMouseUp.rawValue) |
            (CGEventMask(1) << CGEventType.otherMouseDragged.rawValue) |
            (CGEventMask(1) << CGEventType.mouseMoved.rawValue)
        guard let newTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            updateMenu()
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)
        tap = newTap
        runLoopSource = source
        updateMenu()
    }

    private func destroyTap() {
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
        cancelPan()
        stopInertia()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    // MARK: 事件回调入口

    func handle(event: CGEvent) -> Unmanaged<CGEvent>? {
        // 自己合成的事件（含重放的后退点击）：原样放行，绝不二次处理，避免自激循环。
        if SyntheticScroll.isMine(event) {
            return Unmanaged.passUnretained(event)
        }

        switch event.type {
        case .scrollWheel:
            return handleScroll(event)
        case .otherMouseDown, .otherMouseUp, .otherMouseDragged, .mouseMoved:
            return handleMouse(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func handleScroll(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard enabled else { return Unmanaged.passUnretained(event) }

        let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        if isContinuous {
            // 触控板 / 妙控鼠标等连续事件：立刻停惯性，事件一个字节都不改。
            stopInertia()
            return Unmanaged.passUnretained(event)
        }

        // 侧键按住期间不抢滚轮手势，避免两个手势叠在一起。
        guard !panMachine.isActive else { return Unmanaged.passUnretained(event) }

        let units = InertiaEngine.wheelUnits(
            lineDelta: event.getIntegerValueField(.scrollWheelEventDeltaAxis1),
            pointDelta: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
            fixedDelta: event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        )
        guard units != 0 else { return Unmanaged.passUnretained(event) }

        let timestamp = Double(event.timestamp) / 1_000_000_000.0
        let wasInertiaActive = engine.active
        let previousAxis = engine.axis
        switch engine.physical(deltaUnits: units, timestamp: timestamp) {
        case .ignored:
            break
        case .restarted:
            // 旧的一波动量先收尾，新方向/新轴从下一帧重新 began。
            pixelRemainder = 0
            if wasInertiaActive && momentumBegun {
                postMomentum(axis: previousAxis, deltaPoints: 0, phase: .ended)
                momentumBegun = false
            }
        case .started, .continued:
            break
        }
        startStepTimer()
        return Unmanaged.passUnretained(event)
    }

    private func handleMouse(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard enabled else { return Unmanaged.passUnretained(event) }

        let button = event.getIntegerValueField(.mouseEventButtonNumber)
        let point = event.location
        let timestamp = Double(event.timestamp) / 1_000_000_000.0

        // 重放点击刚发出时，即使系统丢掉标记也强制放行，避免“吞掉→再重放”的死循环。
        let isButtonEvent = event.type == .otherMouseDown ||
            event.type == .otherMouseUp ||
            event.type == .otherMouseDragged
        if isButtonEvent,
           button == panMachine.config.backButtonNumber,
           CFAbsoluteTimeGetCurrent() < replayGuardUntil {
            return Unmanaged.passUnretained(event)
        }

        switch event.type {
        case .otherMouseDown:
            guard button == panMachine.config.backButtonNumber else {
                return Unmanaged.passUnretained(event)
            }
            // 异常情况下（丢过 up、重复 down）先把旧平移收尾。
            cancelPan()
            stopInertia()
            if case .engaged = panMachine.mouseDown(button: button,
                                                    at: point,
                                                    timestamp: timestamp) {
                panPixelRemainder = 0
                panDownEvent = event.copy()
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .otherMouseUp:
            guard button == panMachine.config.backButtonNumber, panMachine.isActive else {
                return Unmanaged.passUnretained(event)
            }
            let result = panMachine.mouseUp(button: button,
                                            at: point,
                                            timestamp: timestamp)
            let downEvent = panDownEvent
            panDownEvent = nil
            panPixelRemainder = 0
            switch result {
            case .ignored:
                return Unmanaged.passUnretained(event)
            case .replay:
                guard let downEvent else { return Unmanaged.passUnretained(event) }
                replayBackClick(down: downEvent, up: event)
                return nil
            case .finish(let actions, let releaseVelocity):
                postPanActions(actions)
                if abs(releaseVelocity) >= panMachine.config.releaseVelocityThreshold,
                   engine.start(velocity: releaseVelocity,
                                axis: .horizontal,
                                timestamp: timestamp) {
                    pixelRemainder = 0
                    startStepTimer()
                }
                return nil
            }

        case .otherMouseDragged:
            guard panMachine.isActive,
                  button == panMachine.config.backButtonNumber else {
                return Unmanaged.passUnretained(event)
            }
            let actions = panMachine.mouseMoved(to: point, timestamp: timestamp)
            postPanActions(actions)
            return nil

        case .mouseMoved:
            guard panMachine.isActive else { return Unmanaged.passUnretained(event) }
            let actions = panMachine.mouseMoved(to: point, timestamp: timestamp)
            postPanActions(actions)
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: 惯性驱动

    private func startStepTimer() {
        guard stepTimer == nil, engine.active else { return }
        let timer = Timer(timeInterval: engine.config.frameInterval, repeats: true) { [weak self] _ in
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
        guard let frame = engine.step() else {
            stopStepTimer()
            return
        }

        let pixels = accumulatePixels(frame.delta)

        if !momentumBegun {
            if pixels == 0 {
                if frame.isFinal {
                    // 速度低到一个像素都凑不出来；不发空手势。
                    pixelRemainder = 0
                    stopStepTimer()
                }
                return
            }
            momentumBegun = true
            momentumAxis = frame.axis
            postMomentum(axis: frame.axis, deltaPoints: pixels, phase: .began)
        } else {
            postMomentum(axis: frame.axis, deltaPoints: pixels, phase: .changed)
        }

        if frame.isFinal {
            let axis = frame.axis
            pixelRemainder = 0
            postMomentum(axis: axis, deltaPoints: 0, phase: .ended)
            momentumBegun = false
            stopStepTimer()
        }
    }

    private func accumulatePixels(_ delta: Double) -> Int {
        pixelRemainder += delta
        let whole = pixelRemainder.rounded(.towardZero)
        pixelRemainder -= whole
        return Int(whole)
    }

    private func accumulatePanPixels(_ delta: Double) -> Int {
        panPixelRemainder += delta
        let whole = panPixelRemainder.rounded(.towardZero)
        panPixelRemainder -= whole
        return Int(whole)
    }

    private func postMomentum(axis: ScrollAxis,
                              deltaPoints: Int,
                              phase: MomentumPhase) {
        SyntheticScroll.momentumEvent(axis: axis,
                                      deltaPoints: deltaPoints,
                                      phase: phase)?
            .post(tap: .cghidEventTap)
    }

    private func postPanActions(_ actions: [PanMachine.Action]) {
        for action in actions {
            switch action {
            case .scroll(let delta, let phase):
                if phase == .ended {
                    panPixelRemainder = 0
                    SyntheticScroll.gestureEvent(axis: .horizontal,
                                                 deltaPoints: 0,
                                                 phase: .ended)?
                        .post(tap: .cghidEventTap)
                    continue
                }
                let pixels = accumulatePanPixels(delta)
                if phase == .changed && pixels == 0 { continue }
                SyntheticScroll.gestureEvent(axis: .horizontal,
                                             deltaPoints: pixels,
                                             phase: phase)?
                    .post(tap: .cghidEventTap)
            }
        }
    }

    private func replayBackClick(down: CGEvent, up: CGEvent) {
        guard let downCopy = down.copy(),
              let upCopy = up.copy() else { return }
        SyntheticScroll.markForReplay(downCopy)
        SyntheticScroll.markForReplay(upCopy)
        replayGuardUntil = CFAbsoluteTimeGetCurrent() + 0.3
        downCopy.post(tap: .cghidEventTap)
        // 给目标 App 一点时间处理 down/up，太密时个别 App 会吞掉点击。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            upCopy.post(tap: .cghidEventTap)
        }
    }

    private func cancelPan() {
        panDownEvent = nil
        panPixelRemainder = 0
        postPanActions(panMachine.cancel())
    }

    /// 立刻停下，并给目标 App 一个 momentum ended 收尾。
    private func stopInertia() {
        stopStepTimer()
        let wasActive = engine.active
        engine.cancel()
        pixelRemainder = 0
        if wasActive && momentumBegun {
            postMomentum(axis: momentumAxis, deltaPoints: 0, phase: .ended)
        }
        momentumBegun = false
    }
}

// MARK: - C 回调

private let eventTapCallback: CGEventTapCallBack = { proxy, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let delegate = Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue()

    switch type {
    case .scrollWheel, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .mouseMoved:
        return delegate.handle(event: event)
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        delegate.reenableTapAfterSystemDisable()
        return Unmanaged.passUnretained(event)
    default:
        return Unmanaged.passUnretained(event)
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

    private static let dt = 1.0 / 120.0
    private static let decay = 0.94
    private static let threshold = 10.0

    private static func engine(speed: Double = 1.0,
                               decay: Double = Self.decay,
                               threshold: Double = Self.threshold) -> InertiaEngine {
        InertiaEngine(config: InertiaConfig(speedMultiplier: speed,
                                            decay: decay,
                                            stopThreshold: threshold,
                                            frameInterval: dt))
    }

    static func run() -> Bool {
        var harness = Harness()
        print("Wheel Inertia self-test")

        testPhysics(&harness)
        testInterruptions(&harness)
        testMultiplierLinear(&harness)
        testWheelUnits(&harness)
        testSyntheticEvent(&harness)
        testPanDirectionAndSensitivity(&harness)
        testPanPhasesAndRelease(&harness)
        testPanShortClick(&harness)
        testPanLongHold(&harness)
        testPanGating(&harness)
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

    private static func testPhysics(_ harness: inout Harness) {
        print("\n[1] 积分序列 / 解析总位移 / 阈值停止")
        var e = engine()
        let outcome = e.physical(deltaUnits: 1, timestamp: 1000)
        harness.check(outcome == .started, "单个滚轮格启动惯性")
        let v0 = e.velocity
        harness.check(v0 > 0, "初速方向正确", "v0=\(v0)")

        var deltas: [Double] = []
        var phases: [MomentumPhase] = []
        var allVertical = true
        while let frame = e.step() {
            deltas.append(frame.delta)
            phases.append(frame.phase)
            allVertical = allVertical && frame.axis == .vertical
        }

        harness.check(!deltas.isEmpty, "产出了惯性帧")
        harness.check(allVertical, "垂直惯性帧的 axis 都是 vertical")
        harness.check(phases.first == .began, "首帧 momentum phase = began")
        harness.check(phases.dropFirst().allSatisfy { $0 == .changed },
                      "后续帧 momentum phase = changed")
        harness.check(zip(deltas, deltas.dropFirst()).allSatisfy { abs($1) < abs($0) },
                      "每帧位移单调递减")

        let n = Double(deltas.count)
        let analytic = v0 * dt * (1 - pow(decay, n)) / (1 - decay)
        let total = deltas.reduce(0, +)
        let error = abs(total - analytic)
        harness.check(error <= 1e-9 * max(1, abs(analytic)),
                      "总位移与解析式一致",
                      "sum=\(total) analytic=\(analytic) err=\(error)")

        let lastPreStopSpeed = v0 * pow(decay, n - 1)
        harness.check(lastPreStopSpeed * decay < threshold,
                      "速度降到阈值以下才停止",
                      "last=\(lastPreStopSpeed * decay) threshold=\(threshold)")
        harness.check(!e.active, "停止后 active = false")
        harness.check(e.step() == nil, "停止后不再产出帧")

        print(String(format: "     v0=%.1f 点/秒, %d 帧, 总位移=%.2f 点", v0, deltas.count, total))

        // 阈值越高，跑得越短。
        var high = engine(threshold: 100)
        _ = high.physical(deltaUnits: 1, timestamp: 1000)
        var highFrames = 0
        while high.step() != nil { highFrames += 1 }
        harness.check(highFrames < deltas.count, "提高阈值会提前停止",
                      "\(highFrames) < \(deltas.count)")
    }

    private static func testInterruptions(_ harness: inout Harness) {
        print("\n[2] 同向续上 / 反向换向 / 间隔重置")

        var e = engine()
        _ = e.physical(deltaUnits: 1, timestamp: 1000)
        for _ in 0..<4 { _ = e.step() }
        let before = e.velocity
        let same = e.physical(deltaUnits: 1, timestamp: 1000.03)
        harness.check(same == .continued, "同向且间隔内的新事件 = continued")
        harness.check(e.velocity > before, "同向事件叠加冲量",
                      "\(before) -> \(e.velocity)")

        let reverse = e.physical(deltaUnits: -2, timestamp: 1000.06)
        harness.check(reverse == .restarted, "反向事件 = restarted")
        harness.check(e.velocity < 0, "反向事件立即改变速度方向")
        let next = e.step()
        harness.check(next != nil && next!.delta < 0, "反向后的下一帧位移为负")

        var gapped = engine()
        _ = gapped.physical(deltaUnits: 1, timestamp: 1000)
        let reset = gapped.physical(deltaUnits: 1, timestamp: 1000.5)
        harness.check(reset == .restarted, "超过续接窗口同向事件也会重置手势")
        harness.check(abs(gapped.velocity - InertiaEngine.impulsePerUnit) < 0.000001,
                      "间隔过久不叠加冲量")

        var horizontal = engine()
        harness.check(horizontal.start(velocity: 600, axis: .horizontal, timestamp: 1000),
                      "可直接以外部速度启动水平惯性")
        let horizontalFrame = horizontal.step()
        harness.check(horizontalFrame?.axis == .horizontal && horizontalFrame!.delta > 0,
                      "水平惯性帧方向为「向右」")
        let takeover = horizontal.physical(deltaUnits: 1, timestamp: 1000.1)
        harness.check(takeover == .restarted && horizontal.axis == .vertical,
                      "垂直滚轮接管水平惯性并切换轴")

        var canceled = engine()
        _ = canceled.physical(deltaUnits: 1, timestamp: 1000)
        _ = canceled.step()
        harness.check(canceled.cancel(), "cancel 报告有惯性在跑")
        harness.check(!canceled.active && canceled.step() == nil, "cancel 后立即停止")
    }

    private static func testMultiplierLinear(_ harness: inout Harness) {
        print("\n[3] 倍率线性")
        var base = engine(speed: 1.0)
        var fast = engine(speed: 2.5)
        _ = base.physical(deltaUnits: 2, timestamp: 1000)
        _ = fast.physical(deltaUnits: 2, timestamp: 1000)
        let ratio = fast.velocity / base.velocity
        harness.check(abs(ratio - 2.5) < 1e-12, "初速与倍率严格成正比",
                      "ratio=\(ratio)")
    }

    private static func testWheelUnits(_ harness: inout Harness) {
        print("\n[4] 物理事件单位归一")
        harness.check(InertiaEngine.wheelUnits(lineDelta: 1, pointDelta: 10,
                                               fixedDelta: 0.3) == 1,
                      "有行增量时优先用行增量")
        harness.check(abs(InertiaEngine.wheelUnits(lineDelta: 0, pointDelta: 15,
                                                   fixedDelta: 0) - 1.5) < 1e-12,
                      "只有像素增量时按 10 像素/格归一")
        harness.check(InertiaEngine.wheelUnits(lineDelta: 0, pointDelta: 0,
                                               fixedDelta: 2) == 2,
                      "只有定点增量时直接使用")
        harness.check(InertiaEngine.wheelUnits(lineDelta: 0, pointDelta: 0,
                                               fixedDelta: 0) == 0,
                      "全零 delta 不启动惯性")
    }

    private static func testSyntheticEvent(_ harness: inout Harness) {
        print("\n[5] 合成事件字段 / 轴 / 自识别标记")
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
        harness.check(vertical.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) == 12,
                      "垂直 fixedPtDeltaAxis1 与像素一致")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 0,
                      "行增量清零，避免双重滚动")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventScrollPhase) == 0,
                      "惯性事件的 scrollPhase = 0")
        harness.check(vertical.getIntegerValueField(.scrollWheelEventMomentumPhase) ==
                      MomentumPhase.changed.rawValue,
                      "垂直 momentumPhase 正确")

        harness.check(horizontal.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == -12,
                      "内部向右 +12 → axis2 = -12（CG 正方向向左）")
        harness.check(horizontal.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2) == -12,
                      "水平 fixedPtDeltaAxis2 与像素一致")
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
        harness.check(SyntheticScroll.isMine(replay), "重放的后退点击可被自己识别")
    }

    private static func point(_ x: Double) -> CGPoint {
        CGPoint(x: CGFloat(x), y: 100)
    }

    private static func testPanDirectionAndSensitivity(_ harness: inout Harness) {
        print("\n[6] 侧键平移：方向 / 灵敏度 / 死区")

        var p = PanMachine(config: PanConfig(sensitivity: 1.0))
        harness.check(p.mouseDown(button: 3, at: point(100), timestamp: 1000) == .engaged,
                      "后退键按下进入平移模式")
        harness.check(p.mouseMoved(to: point(102), timestamp: 1000.01).isEmpty,
                      "移动 < 3 点不产生滚动事件")
        let began = p.mouseMoved(to: point(110), timestamp: 1000.02)
        harness.check(began == [.scroll(delta: 10, phase: .began)],
                      "向右移动 10 点 → 内部 +10 点 began",
                      "\(began)")
        let changed = p.mouseMoved(to: point(115), timestamp: 1000.03)
        harness.check(changed == [.scroll(delta: 5, phase: .changed)],
                      "继续右移 → changed 位移线性",
                      "\(changed)")
        let back = p.mouseMoved(to: point(110), timestamp: 1000.04)
        harness.check(back == [.scroll(delta: -5, phase: .changed)],
                      "反向移动立即反向",
                      "\(back)")

        var fast = PanMachine(config: PanConfig(sensitivity: 2.0))
        _ = fast.mouseDown(button: 3, at: point(100), timestamp: 1000)
        let fastBegan = fast.mouseMoved(to: point(110), timestamp: 1000.02)
        harness.check(fastBegan == [.scroll(delta: 20, phase: .began)],
                      "灵敏度 2× 时位移严格加倍",
                      "\(fastBegan)")

        var reversed = PanMachine(config: PanConfig(sensitivity: 1.0, reverse: true))
        _ = reversed.mouseDown(button: 3, at: point(100), timestamp: 1000)
        let reversedBegan = reversed.mouseMoved(to: point(110), timestamp: 1000.02)
        harness.check(reversedBegan == [.scroll(delta: -10, phase: .began)],
                      "反向开关翻转平移方向",
                      "\(reversedBegan)")
    }

    private static func testPanPhasesAndRelease(_ harness: inout Harness) {
        print("\n[7] 侧键平移 phase 序列 / 松手惯性尾巴")
        var p = PanMachine(config: PanConfig(sensitivity: 1.0))
        _ = p.mouseDown(button: 3, at: point(0), timestamp: 1000)
        var actions = p.mouseMoved(to: point(10), timestamp: 1000.02)
        actions += p.mouseMoved(to: point(30), timestamp: 1000.04)
        actions += p.mouseMoved(to: point(50), timestamp: 1000.06)
        let up = p.mouseUp(button: 3, at: point(60), timestamp: 1000.08)

        var releaseVelocity = 0.0
        switch up {
        case .finish(let upActions, let velocity):
            actions += upActions
            releaseVelocity = velocity
        default:
            harness.check(false, "长按移动松手应为 finish")
        }

        let phases = actions.map { action -> GesturePhase in
            if case .scroll(_, let phase) = action { return phase }
            return .ended
        }
        harness.check(phases.first == .began, "手势首个事件 phase = began")
        harness.check(phases.contains(.changed), "中间有 changed")
        harness.check(phases.last == .ended, "松手发 ended")
        harness.check(actions.allSatisfy { action in
            if case .scroll(let delta, _) = action { return delta >= 0 }
            return false
        }, "向右平移的位移都为正")
        harness.check(abs(releaseVelocity - 750) < 1,
                      "松手速度估计为 750 点/秒",
                      "\(releaseVelocity)")

        var e = engine()
        harness.check(e.start(velocity: releaseVelocity, axis: .horizontal,
                              timestamp: 1000.08),
                      "松手启动水平惯性")
        var tail: [Double] = []
        var tailPhases: [MomentumPhase] = []
        var allHorizontal = true
        while let frame = e.step() {
            tail.append(frame.delta)
            tailPhases.append(frame.phase)
            allHorizontal = allHorizontal && frame.axis == .horizontal
        }
        harness.check(!tail.isEmpty && allHorizontal, "惯性尾巴是水平轴")
        harness.check(tail.allSatisfy { $0 > 0 }, "惯性尾巴方向与平移一致")
        harness.check(zip(tail, tail.dropFirst()).allSatisfy { abs($1) < abs($0) },
                      "惯性尾巴单调递减")
        harness.check(tailPhases.first == .began, "尾巴首帧 momentum began")
        harness.check(!e.active, "尾巴降到阈值以下停止")
    }

    private static func testPanShortClick(_ harness: inout Harness) {
        print("\n[8] 短按不动 → 重放后退点击")
        var p = PanMachine(config: PanConfig())
        harness.check(p.mouseDown(button: 3, at: point(100), timestamp: 1000) == .engaged,
                      "按下后退键")
        harness.check(p.mouseMoved(to: point(102), timestamp: 1000.10).isEmpty,
                      "短按期间 2 点抖动不产生滚动")
        let result = p.mouseUp(button: 3, at: point(102), timestamp: 1000.15)
        harness.check(result == .replay, "2 点 / 150 ms → replay")
        harness.check(!p.isActive, "replay 后状态机复位")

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
        print("\n[9] 长按零移动 → 空 began/ended，不后退")
        var p = PanMachine(config: PanConfig())
        _ = p.mouseDown(button: 3, at: point(100), timestamp: 1000)
        let result = p.mouseUp(button: 3, at: point(100), timestamp: 1000.40)
        harness.check(result == .finish(actions: [
            .scroll(delta: 0, phase: .began),
            .scroll(delta: 0, phase: .ended),
        ], releaseVelocity: 0), "400 ms 不动 → began/ended 空事件")
        harness.check(!p.isActive, "长按结束后状态机复位")
    }

    private static func testPanGating(_ harness: inout Harness) {
        print("\n[10] 前进键 / 开关关闭 → 零拦截零合成")
        var forward = PanMachine(config: PanConfig(backButtonNumber: 3))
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

    private static func testPanCancelAndReverse(_ harness: inout Harness) {
        print("\n[11] 取消收尾 / 反向松手速度")
        var p = PanMachine(config: PanConfig())
        _ = p.mouseDown(button: 3, at: point(0), timestamp: 1000)
        _ = p.mouseMoved(to: point(20), timestamp: 1000.02)
        harness.check(p.cancel() == [.scroll(delta: 0, phase: .ended)],
                      "取消已开始的平移会补 ended")
        harness.check(!p.isActive && p.cancel().isEmpty, "取消后状态机复位")

        var r = PanMachine(config: PanConfig(sensitivity: 1.0))
        _ = r.mouseDown(button: 3, at: point(0), timestamp: 1000)
        _ = r.mouseMoved(to: point(40), timestamp: 1000.04)
        _ = r.mouseMoved(to: point(10), timestamp: 1000.08)
        guard case .finish(_, let velocity) =
                r.mouseUp(button: 3, at: point(0), timestamp: 1000.10) else {
            harness.check(false, "反向移动后能正常松手")
            return
        }
        harness.check(velocity < 0, "反向移动后松手速度为负（向左）",
                      "\(velocity)")
    }
}

// MARK: - 入口

if CommandLine.arguments.contains("--debug-buttons") {
    DebugButtons.run()
}

if CommandLine.arguments.contains("--self-test") {
    exit(SelfTest.run() ? 0 : 1)
}

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
_ = application.setActivationPolicy(.accessory)
application.run()
