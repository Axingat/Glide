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
    let delta: Double          // 本帧应滚动的点数（带符号）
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
        let sameDirection = wasActive && (velocity > 0 ? 1.0 : -1.0) == direction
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
            frameIndex = 0
        }
        lastPhysicalTimestamp = timestamp
        active = true

        if continuing { return .continued }
        return wasActive ? .restarted : .started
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
            return InertiaFrame(delta: delta, phase: phase, isFinal: true)
        }
        return InertiaFrame(delta: delta, phase: phase, isFinal: false)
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

// MARK: - 合成事件

/// 只由本进程生成、带双标记的 momentum 事件。
enum SyntheticScroll {
    static let magic: Int64 = 0x574845454C494E41          // "WHEELINA"
    static let ownerMarker: Int64 = 0x494E45525449414C    // "INERTIAL"
    static let maxPixelDelta = 2000
    private static let source = CGEventSource(stateID: .privateState)

    static func event(deltaPoints: Int, phase: MomentumPhase) -> CGEvent? {
        guard let source else { return nil }
        let clamped = max(min(deltaPoints, maxPixelDelta), -maxPixelDelta)
        guard let event = CGEvent(scrollWheelEvent2Source: source,
                                  units: .pixel,
                                  wheelCount: 2,
                                  wheel1: Int32(clamped),
                                  wheel2: 0,
                                  wheel3: 0) else { return nil }

        // 像素为单位、连续事件、只走 momentum phase。
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: 0)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(clamped))
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(clamped))
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: phase.rawValue)

        // 魔数 + 内部状态：自己发出的事件必须被自己跳过。
        event.setIntegerValueField(.eventSourceUserData, value: magic)
        event.setIntegerValueField(.eventSourceUserID, value: ownerMarker)
        return event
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
    }

    private static let speedChoices: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0]
    private static let decayChoices: [Double] = [0.85, 0.88, 0.90, 0.92, 0.94, 0.96, 0.98]
    private static let thresholdChoices: [Double] = [1, 5, 10, 20, 50, 100]

    private let defaults = UserDefaults.standard
    private var engine = InertiaEngine(config: InertiaConfig())

    private var enabled = true
    private var speed = 1.0
    private var decay = 0.94
    private var threshold = 10.0

    private var trusted = false
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var permissionTimer: Timer?
    private var stepTimer: Timer?

    private var pixelRemainder = 0.0
    private var momentumBegun = false

    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var statusMenuItem: NSMenuItem!
    private var toggleMenuItem: NSMenuItem!
    private var speedMenu: NSMenu!
    private var decayMenu: NSMenu!
    private var thresholdMenu: NSMenu!

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: [
            Key.enabled: true,
            Key.speed: 1.0,
            Key.decay: 0.94,
            Key.threshold: 10.0,
        ])
        loadSettings()
        setupStatusItem()
        startPermissionPolling()
        refreshEnvironment(force: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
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
    }

    private func persistSettings() {
        defaults.set(enabled, forKey: Key.enabled)
        defaults.set(speed, forKey: Key.speed)
        defaults.set(decay, forKey: Key.decay)
        defaults.set(threshold, forKey: Key.threshold)
    }

    private func applyConfig() {
        engine.config = InertiaConfig(speedMultiplier: speed,
                                      decay: decay,
                                      stopThreshold: threshold,
                                      frameInterval: engine.config.frameInterval)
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

        toggleMenuItem = NSMenuItem(title: "启用惯性滚动",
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
        statusItem.button?.toolTip = tooltip
    }

    private func mark(_ submenu: NSMenu, value: Double) {
        for item in submenu.items {
            guard let number = item.representedObject as? NSNumber else { continue }
            item.state = abs(number.doubleValue - value) < 0.000001 ? .on : .off
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateMenu()
    }

    // MARK: 菜单动作

    @objc private func toggleEnabled() {
        enabled.toggle()
        defaults.set(enabled, forKey: Key.enabled)
        if enabled {
            refreshEnvironment(force: true)
        } else {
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

    @objc private func restoreDefaults() {
        enabled = true
        speed = 1.0
        decay = 0.94
        threshold = 10.0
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
            if tap != nil { destroyTap() }
            stopInertia()
        } else if enabled {
            if tap == nil { createTap() }
        } else {
            if tap != nil { destroyTap() }
        }

        if trustChanged || force {
            updateMenu()
        }
    }

    private func createTap() {
        guard tap == nil, trusted, enabled else { return }

        let mask = CGEventMask(1) << CGEventType.scrollWheel.rawValue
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
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    // MARK: 事件回调入口

    func handle(event: CGEvent) -> Unmanaged<CGEvent>? {
        // 自己合成的事件：原样放行，绝不参与物理判定，避免自激循环。
        if SyntheticScroll.isMine(event) {
            return Unmanaged.passUnretained(event)
        }

        let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        if isContinuous {
            // 触控板 / 妙控鼠标等连续事件：立刻停惯性，事件一个字节都不改。
            stopInertia()
            return Unmanaged.passUnretained(event)
        }

        guard enabled else { return Unmanaged.passUnretained(event) }

        let units = InertiaEngine.wheelUnits(
            lineDelta: event.getIntegerValueField(.scrollWheelEventDeltaAxis1),
            pointDelta: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
            fixedDelta: event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        )
        guard units != 0 else { return Unmanaged.passUnretained(event) }

        let timestamp = Double(event.timestamp) / 1_000_000_000.0
        switch engine.physical(deltaUnits: units, timestamp: timestamp) {
        case .ignored:
            break
        case .restarted:
            // 旧的一波动量先收尾，新方向从下一帧重新 began。
            pixelRemainder = 0
            if momentumBegun {
                postSynthetic(deltaPoints: 0, phase: .ended)
                momentumBegun = false
            }
        case .started, .continued:
            break
        }
        startStepTimer()
        return Unmanaged.passUnretained(event)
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
            postSynthetic(deltaPoints: pixels, phase: .began)
        } else {
            postSynthetic(deltaPoints: pixels, phase: .changed)
        }

        if frame.isFinal {
            pixelRemainder = 0
            postSynthetic(deltaPoints: 0, phase: .ended)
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

    private func postSynthetic(deltaPoints: Int, phase: MomentumPhase) {
        SyntheticScroll.event(deltaPoints: deltaPoints, phase: phase)?
            .post(tap: .cghidEventTap)
    }

    /// 立刻停下，并给目标 App 一个 momentum ended 收尾。
    private func stopInertia() {
        stopStepTimer()
        let wasActive = engine.cancel()
        pixelRemainder = 0
        if wasActive && momentumBegun {
            postSynthetic(deltaPoints: 0, phase: .ended)
        }
        momentumBegun = false
    }
}

// MARK: - C 回调

private let eventTapCallback: CGEventTapCallBack = { proxy, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let delegate = Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue()

    switch type {
    case .scrollWheel:
        return delegate.handle(event: event)
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        delegate.reenableTapAfterSystemDisable()
        return Unmanaged.passUnretained(event)
    default:
        return Unmanaged.passUnretained(event)
    }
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
        while let frame = e.step() {
            deltas.append(frame.delta)
            phases.append(frame.phase)
        }

        harness.check(!deltas.isEmpty, "产出了惯性帧")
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
        print("\n[5] 合成事件字段 / 自识别标记")
        guard let event = SyntheticScroll.event(deltaPoints: 12, phase: .changed) else {
            harness.check(false, "能创建合成 CGEvent")
            return
        }
        harness.check(event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1,
                      "isContinuous = 1（按触控板处理）")
        harness.check(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 12,
                      "pointDeltaAxis1 = 像素位移")
        harness.check(event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) == 12,
                      "fixedPtDeltaAxis1 与像素位移一致")
        harness.check(event.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 0,
                      "行增量清零，避免双重滚动")
        harness.check(event.getIntegerValueField(.scrollWheelEventScrollPhase) == 0,
                      "scrollPhase = 0（纯 momentum）")
        harness.check(event.getIntegerValueField(.scrollWheelEventMomentumPhase) ==
                      MomentumPhase.changed.rawValue,
                      "momentumPhase 正确")
        harness.check(event.getIntegerValueField(.eventSourceUserData) == SyntheticScroll.magic,
                      "sourceUserData 魔数正确")
        harness.check(SyntheticScroll.isMine(event), "自识别标记命中")
        harness.check(!SyntheticScroll.isMine(CGEvent(source: nil)!),
                      "普通空事件不会被误认")

        let ended = SyntheticScroll.event(deltaPoints: 0, phase: .ended)
        harness.check(ended?.getIntegerValueField(.scrollWheelEventMomentumPhase) ==
                      MomentumPhase.ended.rawValue,
                      "ended 事件 phase 正确")
    }
}

// MARK: - 入口

if CommandLine.arguments.contains("--self-test") {
    exit(SelfTest.run() ? 0 : 1)
}

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
_ = application.setActivationPolicy(.accessory)
application.run()
