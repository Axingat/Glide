import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore
// MARK: - 菜单栏 App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private struct AxisRuntime {
        var engine: InertiaEngine

        init(config: InertiaConfig) {
            engine = InertiaEngine(config: config)
        }
    }

    private enum MenuLayout {
        static let speedTitle = "滚动速度"
        static let checkUpdateTitle = "检查更新…"
        static let checkingUpdateTitle = "检查更新中…"

        static func toggleTitle(enabled: Bool) -> String {
            "\(enabled ? "●" : "○") 启用"
        }

        static func versionTitle(_ version: String) -> String {
            "Glide \(version)"
        }
    }

    private let settingsStore: SettingsStore
    private var settings: Settings
    private let currentVersionText: String
    private let currentVersion: SemanticVersion?
    private let updateStore: UpdateCheckStore
    private let updateChecker: UpdateChecker
    private var updateCheckInFlight = false
    private var verticalAxis = AxisRuntime(config: InertiaConfig())
    private var horizontalAxis = AxisRuntime(config: InertiaConfig())
    private var panMachine = PanMachine(config: PanConfig())

    private var enabled: Bool {
        get { settings.enabled }
        set { settings.enabled = newValue }
    }
    private var panSensitivity: Double {
        get { settings.panSensitivity }
        set { settings.panSensitivity = newValue }
    }
    private var triggerBinding: TriggerBinding {
        get {
            TriggerBinding(kind: settings.triggerKind,
                           buttonNumber: settings.triggerButtonNumber,
                           keyCode: settings.triggerKeyCode,
                           modifiers: settings.triggerModifiers)
        }
        set {
            settings.triggerKind = newValue.kind
            settings.triggerButtonNumber = PanButtonMigration.clamp(newValue.buttonNumber)
            settings.triggerKeyCode = newValue.keyCode
            settings.triggerModifiers = newValue.modifiers
        }
    }
    private var copyPasteEnabled: Bool {
        get { settings.copyPasteEnabled }
        set { settings.copyPasteEnabled = newValue }
    }
    private var copyPaste = CopyPaste()
    private var inertiaPolicy = InertiaTargetPolicy()
    private var targetAliveSnapshot = true
    private var targetAliveChecked = false
    private var targetAliveCheckedAt: TimeInterval = 0
    private let cursorBadge = CursorBadge()
    private var zoomEngine = ZoomEngine()
    private var zoomTimer: Timer?
    private var zoomRightHeld = false

    private var panButtonNumber: Int64 {
        get { triggerBinding.buttonNumber }
        set {
            var binding = triggerBinding
            binding.buttonNumber = PanButtonMigration.clamp(newValue)
            triggerBinding = binding
        }
    }

    private var trusted = false
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var permissionTimer: Timer?

    private var panDownEvent: CGEvent?
    private var replayGuardUntil: CFAbsoluteTime = 0
    private let captureWindowController = CaptureWindowController()
    private var captureModel = CustomTriggerCaptureModel()
    private var captureAwaitingMouseUp: Int64?
    private var captureAwaitingKeyUp: Int64?
    private var panKeyDownEvent: CGEvent?
    private var panKeyUpEvent: CGEvent?
    private var debugLastPoint: CGPoint?
    private var gestureGeneration = 0
    private var gridTimer: Timer?
    private var gridPacer = GridPacer()
    private var lastGridDropped = 0.0
    private var gridFreeMode = false
    private var gridSelectedAxis: ScrollAxis?
    private var lastMomentumHorizontal = 0.0
    private var lastMomentumVertical = 0.0
    private let prewarmQueue = DispatchQueue(label: "local.glide.prewarm",
                                             qos: .utility)
    private var prewarmPolicy = PrewarmPolicy()
    private var hoverDebounce = PrewarmDebounce()
    private var hoverDebounceTimer: Timer?
    private var lastPointerPoint: CGPoint = .zero
    private let appKeyCache = AppKeyCache()
    private let panActiveLock = NSLock()
    private var panActiveSnapshot = false
    private var activationObserver: NSObjectProtocol?
    private(set) var syntheticPostCount = 0

    private var menuBar: MenuBarController!
    private var menu: NSMenu!
    private var toggleMenuItem: NSMenuItem!
    private var speedMenu: NSMenu!
    private var copyPasteRootItem: NSMenuItem!
    private var copyPasteMenu: NSMenu!
    private var zoomRootItem: NSMenuItem!
    private var zoomMenu: NSMenu!
    private var zoomStepMenu: NSMenu!
    private var authItem: NSMenuItem!
    private var panButtonRootItem: NSMenuItem!
    private var panButtonMenu: NSMenu!
    private var updateMenuItem: NSMenuItem!
    private var versionMenuItem: NSMenuItem!

    private var trustActivationObserver: NSObjectProtocol?
    var trustProbeOverride: (() -> Bool)?
    var promptOverride: (() -> Void)?
    var tapRebuildOverride: (() -> Void)?
    var triggerKindRebuildOverride: ((TriggerKind) -> Void)?
    private var didPromptThisLaunch = false
    private(set) var tapRebuildCountForTesting = 0
    private(set) var triggerKindTapRebuildCountForTesting = 0
    private(set) var menuRefreshCountForTesting = 0

    var axisLockForTesting: AxisLockMode { panMachine.config.axisLock }
    var triggerBindingForTesting: TriggerBinding { triggerBinding }
    var isPanActiveForTesting: Bool { panMachine.isActive }
    var suppressOutputForTesting = false
    var suppressPersistenceForTesting = false
    private(set) var replayCountForTesting = 0
    var copyPasteEnabledForTesting: Bool { copyPasteEnabled }
    var postedKeyCountForTesting = 0
    private(set) var postedKeyForTesting: PostedKeyForTesting?
    var windowTargetAliveForTesting: ((InertiaTarget) -> Bool)?
    var windowTargetCaptureForTesting: ((CGPoint) -> InertiaTarget?)?
    var inertiaTargetAliveCheckIntervalForTesting: TimeInterval?
    private(set) var lastMomentumTargetForTesting: InertiaTarget?
    private(set) var momentumDropCountForTesting = 0
    var isInertiaActiveForTesting: Bool {
        verticalAxis.engine.active || horizontalAxis.engine.active
    }
    private(set) var zoomFrameCountForTesting = 0
    private(set) var lastZoomFrameForTesting: ZoomFrame?
    private(set) var lastCommandScrollForTesting: CGEvent?

    struct PostedKeyForTesting: Equatable {
        let keyCode: Int64
        let flags: CGEventFlags
        let tap: CGEventTapLocation
        let marked: Bool
    }

    init(settingsStore: SettingsStore = SettingsStore(),
         currentVersion: String? = nil,
         updateStore: UpdateCheckStore = UpdateCheckStore(),
         updateChecker: UpdateChecker = UpdateChecker()) {
        self.settingsStore = settingsStore
        self.settings = Settings()
        let resolvedVersion = currentVersion ?? AppVersion.current()
        self.currentVersionText = resolvedVersion ?? "未知版本"
        self.currentVersion = resolvedVersion.flatMap { SemanticVersion(raw: $0) }
        self.updateStore = updateStore
        self.updateChecker = updateChecker
        super.init()
        copyPaste.isEnabled = { [weak self] in self?.copyPasteEnabled ?? false }
        copyPaste.emitKey = { [weak self] key in self?.postCommandKey(key) }
        copyPaste.onOutcome = { outcome in
            switch outcome {
            case .copied: DebugPan.log("copy ok")
            case .skippedEmpty: DebugPan.log("copy skipped: empty selection")
            case .emptySelection: DebugPan.log("copy empty")
            }
        }
        copyPaste.onSuccess = { [weak self] in
            self?.cursorBadge.show()
        }
    }

    func setClickThresholdsForTesting(distance: Double, duration: TimeInterval) {
        panMachine.config.clickDistanceThreshold = distance
        panMachine.config.clickDurationThreshold = duration
    }

    func drainGridForTesting() {
        drainGrid()
    }

    func startMomentumForTesting(target: InertiaTarget?,
                                 velocity: Double,
                                 timestamp: TimeInterval) {
        stopAllInertia()
        inertiaPolicy.bind(target)
        targetAliveChecked = false
        targetAliveSnapshot = true
        targetAliveCheckedAt = timestamp
        gridFreeMode = false
        gridSelectedAxis = .vertical
        lastMomentumHorizontal = 0
        lastMomentumVertical = 0
        _ = verticalAxis.engine.start(velocity: velocity,
                                      axis: .vertical,
                                      timestamp: timestamp)
    }

    func stepMomentumForTesting(at now: TimeInterval) {
        stepGridMomentum(now: now)
    }

    func resetForTesting() {
        closeCaptureWindow()
        copyPaste.reset()
        cancelPan()
        stopAllInertia()
        stopZoom()
        replayGuardUntil = 0
        updateMenu()
    }

    func setCopyPasteEnabledForTesting(_ value: Bool) {
        setCopyPasteEnabled(value)
    }

    func setZoomModeForTesting(_ mode: ZoomMode) {
        setZoomMode(mode)
    }

    func configureCopyPasteForTesting(
        changeCount: @escaping () -> Int,
        schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void,
        selectionProbe: @escaping () -> SelectionState = { .unknown }
    ) {
        copyPaste.changeCount = changeCount
        copyPaste.schedule = schedule
        copyPaste.selectionProbe = selectionProbe
    }

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        loadSettings()
        if !currentTrusted() {
            promptAccessibilityOnce()
        }
        setupStatusItem()
        startPermissionPolling()
        refreshEnvironment(force: true)
        installPrewarmObservers()
        installTrustObserver()
        startUpdateCheck(automatic: true)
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
        hoverDebounceTimer?.invalidate()
        hoverDebounceTimer = nil
        closeCaptureWindow()
        copyPaste.reset()
        cursorBadge.hide()
        stopZoom()
        cancelPan()
        stopAllInertia()
        destroyTap()
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    private func loadSettings() {
        settings = settingsStore.load()
        settings = settings.sanitized()
        zoomEngine.stepPerGrid = settings.zoomStep

        let config = InertiaConfig().sanitized()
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

    private func persistSettings() {
        guard !suppressPersistenceForTesting else { return }
        settingsStore.save(settings)
        DebugPan.log("config changed enabled=\(enabled) button=\(panButtonNumber) speed=\(panSensitivity) copyPaste=\(copyPasteEnabled) trigger=\(triggerBinding.displayName)")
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

    /// 指针每次移动/拖动都重置 300ms 静止计时；只有停稳后才发起一次预热。
    private func notePointerActivity(at point: CGPoint) {
        lastPointerPoint = point
        let generation = hoverDebounce.noteActivity(at: CACurrentMediaTime())
        hoverDebounceTimer?.invalidate()
        hoverDebounceTimer = nil
        guard enabled else { return }
        let timer = Timer(timeInterval: PrewarmDebounce.interval, repeats: false) {
            [weak self] _ in
            guard let self else { return }
            self.hoverDebounceTimer = nil
            guard !self.panMachine.isActive, !self.isPanActiveForPrewarm else { return }
            guard self.hoverDebounce.fireIfDue(generation: generation,
                                               now: CACurrentMediaTime()) else { return }
            let point = self.lastPointerPoint
            self.prewarmQueue.async { [weak self] in
                self?.handleStationaryPrewarm(point: point)
            }
        }
        timer.tolerance = 0.03
        RunLoop.main.add(timer, forMode: .common)
        hoverDebounceTimer = timer
    }

    private func handleStationaryPrewarm(point: CGPoint) {
        guard !isPanActiveForPrewarm else { return }
        let key = appKeyCache.appKey(at: point, now: CACurrentMediaTime())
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
        let cached = ScrollProbe.cachedResult(forAppKey: appKey)
        if let cached {
            DebugPan.log("probe prewarm app=\(appKey) result=\(cached.title) cache=yes")
            return
        }
        let now = CACurrentMediaTime()
        let allowed = prewarmPolicy.allow(appKey: appKey, now: now,
                                          panActive: isPanActiveForPrewarm,
                                          isHover: isHover)
        guard PrewarmPlanner.shouldProbe(cached: cached != nil,
                                         panActive: isPanActiveForPrewarm,
                                         policyAllowed: allowed) else {
            DebugPan.log("probe prewarm throttled app=\(appKey)")
            return
        }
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
        menuBar = MenuBarController(delegate: self)
        menu = menuBar.menu
        buildMenu()
        updateMenu()
    }

    private func buildMenu() {
        menu.removeAllItems()
        populateMenu(menu)
    }

    /// 自检用：不创建状态栏，只按真实布局生成菜单。
    func menuTreeForTesting() -> NSMenu {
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

        zoomRootItem = NSMenuItem(title: "缩放", action: nil, keyEquivalent: "")
        zoomMenu = NSMenu(title: "缩放")
        for mode in ZoomMode.allCases {
            let title = mode == .pinch ? "捏合" : "⌘+滚轮"
            let item = NSMenuItem(title: title,
                                  action: #selector(pickZoomMode(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            zoomMenu.addItem(item)
        }
        let stepRoot = NSMenuItem(title: "步长", action: nil, keyEquivalent: "")
        zoomStepMenu = NSMenu(title: "步长")
        for step in ZoomStepConfig.choices {
            let item = NSMenuItem(title: ZoomStepConfig.title(step),
                                  action: #selector(pickZoomStep(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: step)
            zoomStepMenu.addItem(item)
        }
        stepRoot.submenu = zoomStepMenu
        zoomMenu.addItem(stepRoot)
        zoomRootItem.submenu = zoomMenu
        target.addItem(zoomRootItem)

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
        updateMenuItem = NSMenuItem(title: MenuLayout.checkUpdateTitle,
                                    action: #selector(checkForUpdates),
                                    keyEquivalent: "")
        updateMenuItem.target = self
        target.addItem(updateMenuItem)

        versionMenuItem = NSMenuItem(title: MenuLayout.versionTitle(currentVersionText),
                                     action: nil,
                                     keyEquivalent: "")
        versionMenuItem.isEnabled = false
        target.addItem(versionMenuItem)

        target.addItem(.separator())
        let quit = NSMenuItem(title: "退出 Glide",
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
        menuRefreshCountForTesting += 1
        toggleMenuItem.title = MenuLayout.toggleTitle(enabled: enabled)
        authItem?.isHidden = trusted
        panButtonRootItem?.title = "触发键：\(triggerBinding.displayName)"
        mark(speedMenu, value: panSensitivity)
        markCopyPaste()
        markZoomMode()
        markZoomStep()
        rebuildPanButtonMenu()

        let tooltip: String
        if !trusted {
            tooltip = "Glide — 需要辅助功能权限"
        } else if !enabled {
            tooltip = "Glide — 已停用"
        } else if tap == nil {
            tooltip = "Glide — 事件监听未启动"
        } else {
            tooltip = "Glide — 侧键平移已启用"
        }
        menuBar?.toolTip = captureWindowController.isOpen
            ? "Glide — 请按下任意鼠标键或键盘键…"
            : tooltip
    }

    private func mark(_ submenu: NSMenu, value: Double) {
        for item in submenu.items {
            guard let number = item.representedObject as? NSNumber else { continue }
            item.state = abs(number.doubleValue - value) < 0.000001 ? .on : .off
        }
    }

    private func markZoomMode() {
        guard let zoomMenu else { return }
        for item in zoomMenu.items {
            guard let raw = item.representedObject as? String,
                  let mode = ZoomMode(rawValue: raw) else { continue }
            item.state = mode == settings.zoomMode ? .on : .off
        }
    }

    private func markZoomStep() {
        guard let zoomStepMenu else { return }
        for item in zoomStepMenu.items {
            guard let number = item.representedObject as? NSNumber else { continue }
            item.state = abs(number.doubleValue - settings.zoomStep) < 1e-9 ? .on : .off
        }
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
        persistSettings()
        applyConfig()
        if enabled {
            refreshEnvironment(force: true)
        } else {
            closeCaptureWindow()
            copyPaste.reset()
            cancelPan()
            stopAllInertia()
            destroyTap()
            updateMenu()
        }
    }

    @objc private func pickZoomMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = ZoomMode(rawValue: raw) else { return }
        setZoomMode(mode)
    }

    @objc private func pickZoomStep(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        setZoomStep(value)
    }

    @objc private func pickCopyPaste(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.boolValue else { return }
        setCopyPasteEnabled(value)
    }

    private func setCopyPasteEnabled(_ value: Bool) {
        copyPasteEnabled = value
        if !value {
            copyPaste.reset()
        }
        persistSettings()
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
        let oldKind = triggerBinding.kind
        triggerBinding = binding
        copyPaste.reset()
        cancelPan()
        stopAllInertia()
        applyConfig()
        persistSettings()
        updateMenu()
        if oldKind != binding.kind {
            rebuildTapForTriggerKind(binding.kind)
        }
    }

    // MARK: 自定义触发键窗口

    @objc private func openCustomTriggerWindow() {
        guard trusted, tap != nil else { return }
        if captureWindowController.isOpen {
            captureWindowController.bringToFront()
            return
        }
        captureModel.reset()
        captureAwaitingMouseUp = nil
        captureAwaitingKeyUp = nil
        captureWindowController.show(initialStatus: captureModel.statusText,
                                     onConfirm: { [weak self] in
                                         self?.confirmCustomTrigger()
                                     },
                                     onCancel: { [weak self] in
                                         self?.cancelCustomTrigger()
                                     })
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
        guard captureWindowController.isOpen else { return }
        captureWindowController.close()
        captureModel.reset()
        captureAwaitingMouseUp = nil
        captureAwaitingKeyUp = nil
        updateMenu()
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
        let oldTriggerKind = triggerBinding.kind
        triggerBinding = .defaultBinding
        copyPasteEnabled = true
        settings.zoomMode = .pinch
        settings.zoomStep = ZoomStepConfig.defaultValue
        zoomEngine.stepPerGrid = settings.zoomStep
        copyPaste.reset()
        applyConfig()
        persistSettings()
        stopAllInertia()
        if oldTriggerKind != triggerBinding.kind {
            rebuildTapForTriggerKind(triggerBinding.kind)
        }
        refreshEnvironment(force: true)
    }

    // MARK: 更新检查

    @objc private func checkForUpdates() {
        startUpdateCheck(automatic: false)
    }

    private func startUpdateCheck(automatic: Bool) {
        guard !updateCheckInFlight else { return }
        guard let currentVersion else {
            if !automatic {
                showUpdateAlert(title: "无法检查更新",
                                message: "当前版本号不可用。")
            }
            return
        }
        if automatic, !updateStore.shouldCheck() { return }

        updateCheckInFlight = true
        updateStore.recordCheck()
        setUpdateChecking(true)
        updateChecker.check(currentVersion: currentVersion) { [weak self] result in
            guard let self else { return }
            self.updateCheckInFlight = false
            self.setUpdateChecking(false)
            switch result {
            case .success(.newer(let release)):
                self.showNewVersion(release)
            case .success(.upToDate):
                if automatic {
                    DebugPan.log("update check: up to date")
                } else {
                    self.showUpdateAlert(title: "已是最新版本",
                                         message: "当前版本 \(self.currentVersionText) 已是最新。")
                }
            case .failure(let error):
                if automatic {
                    DebugPan.log("update check failed: \(error.localizedDescription)")
                } else {
                    self.showUpdateAlert(title: "检查更新失败",
                                         message: error.localizedDescription)
                }
            }
        }
    }

    private func setUpdateChecking(_ checking: Bool) {
        updateMenuItem?.title = checking
            ? MenuLayout.checkingUpdateTitle
            : MenuLayout.checkUpdateTitle
        updateMenuItem?.isEnabled = !checking
    }

    private func showNewVersion(_ release: ReleaseInfo) {
        let message = "当前版本 \(currentVersionText)，最新版本 \(release.version)。"
        guard let url = release.htmlURL else {
            showUpdateAlert(title: "发现新版本 \(release.tagName)", message: message)
            return
        }
        showUpdateAlert(title: "发现新版本 \(release.tagName)",
                        message: message,
                        actionTitle: "打开发布页",
                        url: url)
    }

    private func showUpdateAlert(title: String,
                                 message: String,
                                 actionTitle: String? = nil,
                                 url: URL? = nil) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        NSApp.activate(ignoringOtherApps: true)
        if let actionTitle {
            alert.addButton(withTitle: actionTitle)
            alert.addButton(withTitle: "稍后")
        } else {
            alert.addButton(withTitle: "好")
        }
        let response = alert.runModal()
        if let url, actionTitle != nil, response == .alertFirstButtonReturn {
            NSWorkspace.shared.open(url)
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
            copyPaste.reset()
            stopZoom()
            cancelPan()
            stopAllInertia()
            if tap != nil { destroyTap() }
        } else if enabled {
            if tap == nil {
                tapRebuildCountForTesting += 1
                if let tapRebuildOverride {
                    tapRebuildOverride()
                } else {
                    createTap()
                }
            }
        } else {
            closeCaptureWindow()
            copyPaste.reset()
            cancelPan()
            stopAllInertia()
            if tap != nil { destroyTap() }
        }

        if trustChanged || force {
            updateMenu()
        }
    }

    func refreshEnvironmentForTesting() {
        refreshEnvironment(force: true)
    }

    func promptAccessibilityOnceForTesting() {
        promptAccessibilityOnce()
    }

    func setTriggerBindingForTesting(_ binding: TriggerBinding) {
        let oldKind = triggerBinding.kind
        triggerBinding = binding
        copyPaste.reset()
        applyConfig()
        updateMenu()
        if oldKind != binding.kind {
            rebuildTapForTriggerKind(binding.kind)
        }
    }

    private func rebuildTapForTriggerKind(_ kind: TriggerKind) {
        guard tap != nil || triggerKindRebuildOverride != nil else { return }
        triggerKindTapRebuildCountForTesting += 1
        DebugPan.log("tap rebuilt for triggerKind=\(kind.rawValue)")
        if let triggerKindRebuildOverride {
            triggerKindRebuildOverride(kind)
            return
        }
        destroyTap()
        createTap()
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
            eventsOfInterest: TapEvents.mask(for: triggerBinding.kind),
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
        NSLog("Glide: tap disabled type=%@ -> re-enabled synchronously",
              type.map { String($0.rawValue) } ?? "-")
        // 禁用期间可能漏掉 up 事件，重启用后立即收尾，避免状态卡住。
        closeCaptureWindow()
        copyPaste.reset()
        stopZoom()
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

        if captureWindowController.isOpen {
            return handleCaptureWindowEvent(event)
        }

        switch event.type {
        case .scrollWheel:
            return handleZoomScroll(event)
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
        gridPacer = GridPacer()
        lastGridDropped = 0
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
                ScrollProbe.request(point: point,
                                    collectChain: DebugPan.enabled) { [weak self] result, report in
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
            if started {
                // 惯性归属于松手时鼠标所在的窗口，之后不再跟随鼠标。
                let point = mouseUpEvent?.location
                    ?? keyUpEvent?.location
                    ?? CGEvent(source: nil)?.location
                    ?? .zero
                bindInertiaTarget(at: point)
            }
            stopGridTimer()
            if started { startGridTimer() }
            return true
        }
    }

    private func handleCaptureWindowEvent(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard captureWindowController.isOpen else {
            return Unmanaged.passUnretained(event)
        }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let inside = captureWindowController.containsScreenPoint(NSEvent.mouseLocation)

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
                    captureWindowController.update(status: captureModel.statusText,
                                                   confirmEnabled: true)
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
        let input = internalGridDelta(raw)
        _ = panMachine.mouseMoved(to: point,
                                  rawDelta: raw,
                                  timestamp: timestamp)
        syncGridAxisPolicy(reason: "pan-lock",
                           incomingHorizontal: input.0,
                           incomingVertical: input.1)
        addGridPending(input.0, input.1)
    }

    private func postCommandKey(_ keyCode: CGKeyCode) {
        let events = SyntheticKeyChord.events(for: keyCode)
        guard events.count == 4,
              events[1].type == .keyDown,
              events[2].type == .keyUp else { return }
        postedKeyCountForTesting += 1
        postedKeyForTesting = PostedKeyForTesting(keyCode: Int64(keyCode),
                                                    flags: events[1].flags,
                                                    tap: .cghidEventTap,
                                                    marked: events.allSatisfy {
                                                        SyntheticScroll.isMine($0)
                                                    })
        guard !suppressOutputForTesting else { return }
        // Command 按下与主键 down 紧邻；主键 up 后再抬 Command。
        events[0].post(tap: .cghidEventTap)
        events[1].post(tap: .cghidEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            events[2].post(tap: .cghidEventTap)
            events[3].post(tap: .cghidEventTap)
        }
    }

    private func zoomWheelPoints(_ event: CGEvent) -> Double {
        let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        let line = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        let point = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
        return ZoomGrid.wheelPoints(continuous: continuous,
                                    lineDelta: line,
                                    pointDelta: point)
    }

    private func handleZoomScroll(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard enabled, zoomRightHeld else {
            return Unmanaged.passUnretained(event)
        }
        let points = zoomWheelPoints(event)
        switch settings.zoomMode {
        case .pinch:
            let frames = zoomEngine.consume(wheelPoints: points,
                                            at: CACurrentMediaTime())
            postZoomFrames(frames)
            startZoomTimerIfNeeded()
            return nil
        case .commandScroll:
            let scaled = points * (settings.zoomStep / ZoomStepConfig.defaultValue)
            guard let commandEvent = CommandScrollZoom.post(points: scaled) else {
                return Unmanaged.passUnretained(event)
            }
            lastCommandScrollForTesting = commandEvent
            if !suppressOutputForTesting {
                commandEvent.post(tap: .cgSessionEventTap)
                syntheticPostCount += 1
            }
            return nil
        }
    }

    private func setZoomMode(_ mode: ZoomMode) {
        settings.zoomMode = mode
        DebugZoom.log("zoom mode -> \(mode.rawValue)")
        stopZoom()
        persistSettings()
        updateMenu()
    }

    private func setZoomStep(_ value: Double) {
        settings.zoomStep = ZoomStepConfig.snapped(value)
        zoomEngine.stepPerGrid = settings.zoomStep
        stopZoom()
        persistSettings()
        updateMenu()
    }

    private func postZoomFrames(_ frames: [ZoomFrame]) {
        for frame in frames {
            zoomFrameCountForTesting += 1
            lastZoomFrameForTesting = frame
            if frame.phase == .began {
                DebugZoom.log("zoom begin")
            } else if frame.phase == .ended {
                DebugZoom.log("zoom end")
            }
            guard let event = GestureZoom.post(magnification: frame.magnification,
                                               phase: frame.phase) else { continue }
            guard !suppressOutputForTesting else { continue }
            event.post(tap: .cgSessionEventTap)
            syntheticPostCount += 1
        }
    }

    private func startZoomTimerIfNeeded() {
        guard zoomTimer == nil else { return }
        let timer = Timer(timeInterval: ZoomEngine.frameInterval, repeats: true) { [weak self] _ in
            self?.flushZoom(at: CACurrentMediaTime())
        }
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        zoomTimer = timer
    }

    private func flushZoom(at now: TimeInterval) {
        postZoomFrames(zoomEngine.flush(at: now))
        if !zoomEngine.isActive {
            zoomTimer?.invalidate()
            zoomTimer = nil
        }
    }

    private func stopZoom() {
        zoomTimer?.invalidate()
        zoomTimer = nil
        zoomEngine.cancel()
        zoomRightHeld = false
    }

    private func handleMouse(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard enabled else { return Unmanaged.passUnretained(event) }

        if event.type == .rightMouseDown { zoomRightHeld = true }
        if event.type == .rightMouseUp { zoomRightHeld = false }

        let button = event.getIntegerValueField(.mouseEventButtonNumber)
        let point = event.location
        let raw = rawDelta(event)
        let timestamp = eventTime(event)
        let isDown = isMouseDownType(event.type)
        let isUp = isMouseUpType(event.type)
        let isDragged = isMouseDraggedType(event.type)

        if event.type == .mouseMoved || isDragged {
            notePointerActivity(at: point)
        }

        if event.type == .leftMouseDown {
            if copyPasteEnabled {
                switch copyPaste.handleLeftDown(at: timestamp) {
                case .pass:
                    break
                case .swallowedForPaste:
                    cancelPan()
                    stopAllInertia()
                    DebugPan.log("paste: post Cmd+V")
                    return nil
                }
            }
            return Unmanaged.passUnretained(event)
        }
        if event.type == .leftMouseUp {
            if copyPasteEnabled, copyPaste.handleLeftUp() {
                return nil
            }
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
            var panStarted = false
            if triggerBinding.kind == .mouse,
               button == triggerBinding.buttonNumber {
                // 异常情况下（丢过 up、重复 down）先把旧平移收尾。
                cancelPan()
                stopAllInertia()
                debugLastPoint = point
                panMachine.config.naturalScrolling = SystemSettings.isNaturalScrolling()
                if case .engaged = panMachine.mouseDown(button: button,
                                                        at: point,
                                                        timestamp: timestamp) {
                    beginPanSession(at: point,
                                    timestamp: timestamp,
                                    downEvent: event.copy(),
                                    keyDownEvent: nil)
                    panStarted = true
                }
            }
            if event.type == .rightMouseDown, button == 1, copyPasteEnabled {
                copyPaste.handleRightDown(at: timestamp, swallowedByPan: panStarted)
            }
            return panStarted ? nil : Unmanaged.passUnretained(event)

        case .rightMouseUp, .otherMouseUp:
            if event.type == .rightMouseUp, button == 1, copyPasteEnabled {
                switch copyPaste.handleRightUp(at: timestamp) {
                case .copy(_, let swallow):
                    cancelPan()
                    stopAllInertia()
                    return swallow ? nil : Unmanaged.passUnretained(event)
                case .swallow:
                    cancelPan()
                    stopAllInertia()
                    return nil
                case .pass:
                    break
                }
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
            // 左键拖拽可提供位移与组合键位移，但事件本身必须原样放行。
            if copyPasteEnabled {
                if copyPaste.swallowsLeftEventsUntilUp {
                    return nil
                }
                copyPaste.noteMovement(dx: Double(raw.width), dy: Double(raw.height))
            }
            if panMachine.isActive {
                feedActivePan(point: point, raw: raw,
                              timestamp: timestamp, label: "left-drag")
            }
            return Unmanaged.passUnretained(event)

        case .rightMouseDragged, .otherMouseDragged:
            if copyPasteEnabled {
                if event.type == .rightMouseDragged, copyPaste.swallowsRightEventsUntilUp {
                    return nil
                }
                copyPaste.noteMovement(dx: Double(raw.width), dy: Double(raw.height))
            }
            // pan 期间接受任何拖拽来源（Chorded/被页面占用的按钮也一样）。
            guard triggerBinding.kind == .mouse,
                  panMachine.isActive else {
                return Unmanaged.passUnretained(event)
            }
            feedActivePan(point: point, raw: raw,
                          timestamp: timestamp, label: "drag")
            return button == triggerBinding.buttonNumber
                ? nil
                : Unmanaged.passUnretained(event)

        case .mouseMoved:
            if copyPasteEnabled {
                copyPaste.noteMovement(dx: Double(raw.width), dy: Double(raw.height))
            }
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
        if gridPacer.droppedPoints > lastGridDropped {
            let dropped = Int((gridPacer.droppedPoints - lastGridDropped).rounded())
            DebugPan.log("pan clamp dropped=\(dropped)")
            lastGridDropped = gridPacer.droppedPoints
        }
        guard abs(p.horizontal) > 1e-12 || abs(p.vertical) > 1e-12 else { return }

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
            inertiaPolicy.reset()
            stopGridTimer()
        }
    }

    /// 动量阶段直接发 v×dt，不走 GridPacer、不受 10pt/tick 限速。
    private func stepGridMomentum(now: TimeInterval) {
        let route = inertiaRoute(at: now)
        let target: InertiaTarget?
        switch route {
        case .drop:
            momentumDropCountForTesting += 1
            DebugPan.log("inertia target gone; drop remaining momentum")
            stopAllInertia()
            return
        case .bound(let bound):
            lastMomentumTargetForTesting = bound
            target = bound
        case .cursor:
            target = nil
        }

        let hFrame = horizontalAxis.engine.step(now: now)
        let vFrame = verticalAxis.engine.step(now: now)
        var h = hFrame?.delta ?? 0
        var v = vFrame?.delta ?? 0

        if gridFreeMode {
            let d = FreeAxisDeadzone.apply(horizontal: h, vertical: v)
            h = d.horizontal
            v = d.vertical
            postGridMomentum(axis: .horizontal, delta: h, target: target)
            postGridMomentum(axis: .vertical, delta: v, target: target)
        } else {
            guard let axis = gridSelectedAxis else { return }
            postGridMomentum(axis: axis,
                             delta: axis == .horizontal ? h : v,
                             target: target)
        }
    }

    /// 松手后距离硬性非递增；定时器抖动导致本帧变大时压回上一帧。
    private func postGridMomentum(axis: ScrollAxis,
                                  delta: Double,
                                  target: InertiaTarget?) {
        guard abs(delta) > 1e-12 else { return }
        let previous = axis == .horizontal ? lastMomentumHorizontal : lastMomentumVertical
        var value = delta
        if previous > 0, abs(value) > previous {
            DebugPan.log("momentum anomaly: delta increased \(abs(value)) > \(previous)")
            value = value < 0 ? -previous : previous
        }
        guard abs(value) > 1e-12 else { return }
        postWheelGrid(axis: axis, deltaPoints: value, target: target)
        if axis == .horizontal {
            lastMomentumHorizontal = abs(value)
        } else {
            lastMomentumVertical = abs(value)
        }
    }

    private func postWheelGrid(axis: ScrollAxis,
                               deltaPoints: Double,
                               target: InertiaTarget? = nil) {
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
        syntheticPostCount += 1
        if suppressOutputForTesting { return }
        if let target {
            SyntheticScroll.address(event, to: target)
            event.postToPid(target.pid)
        } else {
            event.post(tap: .cghidEventTap)
        }
    }

    private func replayTriggerKey(down: CGEvent, up: CGEvent) {
        DebugPan.log("replay trigger key")
        replayCountForTesting += 1
        guard let downCopy = down.copy(),
              let upCopy = up.copy() else { return }
        SyntheticScroll.markForReplay(downCopy)
        SyntheticScroll.markForReplay(upCopy)
        replayGuardUntil = CFAbsoluteTimeGetCurrent() + 0.3
        syntheticPostCount += 1
        if suppressOutputForTesting { return }
        downCopy.post(tap: .cghidEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            self?.syntheticPostCount += 1
            upCopy.post(tap: .cghidEventTap)
        }
    }

    private func replayTriggerClick(down: CGEvent, up: CGEvent) {
        DebugPan.log("replay trigger click")
        replayCountForTesting += 1
        guard let downCopy = down.copy(),
              let upCopy = up.copy() else { return }
        SyntheticScroll.markForReplay(downCopy)
        SyntheticScroll.markForReplay(upCopy)
        replayGuardUntil = CFAbsoluteTimeGetCurrent() + 0.3
        syntheticPostCount += 1
        if suppressOutputForTesting { return }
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
        gridPacer = GridPacer()
        lastMomentumHorizontal = 0
        lastMomentumVertical = 0
        inertiaPolicy.reset()
        targetAliveChecked = false
        targetAliveSnapshot = true
    }

    private func bindInertiaTarget(at point: CGPoint) {
        let target = windowTargetCaptureForTesting?(point)
            ?? WindowTargetResolver.capture(at: point)
        inertiaPolicy.bind(target)
        targetAliveChecked = false
        targetAliveSnapshot = true
        if let target {
            DebugPan.log("inertia target window=\(target.windowID) pid=\(target.pid)")
        } else {
            DebugPan.log("inertia target unknown; fallback cursor")
        }
    }

    /// 每 100ms 最多查一次存活；返回 drop 时调用方必须停止惯性，
    /// 绝不在绑定窗口消失后退回 cghid 投递。
    private func inertiaRoute(at now: TimeInterval) -> InertiaRoute {
        guard let target = inertiaPolicy.target else { return .cursor }
        let interval = inertiaTargetAliveCheckIntervalForTesting ?? 0.1
        if !targetAliveChecked || now - targetAliveCheckedAt >= interval {
            targetAliveChecked = true
            targetAliveCheckedAt = now
            targetAliveSnapshot = windowTargetAliveForTesting?(target)
                ?? WindowTargetResolver.isAlive(target)
        }
        return inertiaPolicy.route(targetAlive: targetAliveSnapshot)
    }
}
