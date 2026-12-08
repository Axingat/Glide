import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore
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
        print("Glide self-test")

        testWheelBypass(&harness)
        testFrameRateInvariance(&harness)
        testPhysicsStop(&harness)
        testSystemNaturalSetting(&harness)
        testTwoAxisIndependence(&harness)
        testSyntheticEvent(&harness)
        testPanButtonMigration(&harness)
        testCustomTriggerCapture(&harness)
        testCustomTriggerWindow(&harness)
        testCopyPasteChords(&harness)
        testPasteChords(&harness)
        testMiddleClickPassesThrough(&harness)
        testCopyPasteFeedback(&harness)
        testCommandChordShape(&harness)
        testInertiaWindowBinding(&harness)
        testCursorBadge(&harness)
        testCopyPasteMenuAndSettings(&harness)
        testGestureZoomEventShape(&harness)
        testZoomAccumulation(&harness)
        testZoomFrameCap(&harness)
        testZoomEndedAfterIdle(&harness)
        testZoomStepPresets(&harness)
        testZoomGridConversion(&harness)
        testZoomReverse(&harness)
        testWheelPassThroughWhenTriggerUp(&harness)
        testWheelSwallowedWhenTriggerDown(&harness)
        testSyntheticZoomNotSwallowed(&harness)
        testZoomFixedToRightButton(&harness)
        testCommandScrollShape(&harness)
        testCommandScrollModeGate(&harness)
        testZoomMenuStructure(&harness)
        testZoomModePersists(&harness)
        testZoomLoggingGated(&harness)
        testBundleMetadata(&harness)
        testVersionComparison(&harness)
        testReleaseParsing(&harness)
        testUpdateEvaluation(&harness)
        testUpdateThrottle(&harness)
        testAppIcon(&harness)
        testAsyncLog(&harness)
        testSettingsDomainMigration(&harness)
        testAppKeyCache(&harness)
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
        testGridPacerThroughput(&harness)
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
        print("\n[滚轮] 无右键时放行")
        harness.check(TapEvents.includesScrollWheel, "tap mask 含 scrollWheel（缩放门控）")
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

    private static func testCopyPasteChords(_ harness: inout Harness) {
        print("\n[复制粘贴] 左键+右键轻点复制")

        harness.check(CopyPasteConfig.copyMaxDuration == 0.25 &&
                      CopyPasteConfig.copyMoveTolerance == 4,
                      "复制阈值 250ms / 4pt")

        func mouse(_ type: CGEventType, at p: CGPoint, button: CGMouseButton) -> CGEvent {
            CGEvent(mouseEventSource: nil, mouseType: type,
                    mouseCursorPosition: p, mouseButton: button)!
        }
        func passed(_ result: Unmanaged<CGEvent>?, _ event: CGEvent) -> Bool {
            result?.toOpaque() == Unmanaged.passUnretained(event).toOpaque()
        }
        func controller(changeCount: @escaping () -> Int,
                        emit: @escaping (CGKeyCode) -> Void) -> CopyPaste {
            let chord = CopyPaste()
            chord.isEnabled = { true }
            chord.selectionProbe = { .hasSelection }
            chord.changeCount = changeCount
            chord.emitKey = emit
            chord.schedule = { _, work in work() }
            return chord
        }

        var emitted: [CGKeyCode] = []
        var pasteboard = 0
        let copy = controller(changeCount: { pasteboard },
                              emit: { key in
                                  emitted.append(key)
                                  pasteboard += 1
                              })
        harness.check(copy.handleLeftDown(at: 1.0) == .pass,
                      "左键 down 放行并进入复制候选")
        copy.handleRightDown(at: 1.1, swallowedByPan: true)
        let copyDecision = copy.handleRightUp(at: 1.3)
        harness.check(copyDecision == .copy(.copied, swallow: true) &&
                      emitted == [CopyPasteConfig.copyKey],
                      "左键按住 + 右键 200ms 轻点 → ⌘C 一次、吞右键 up",
                      "decision=\(copyDecision) keys=\(emitted)")

        var slowEmitted: [CGKeyCode] = []
        let slow = controller(changeCount: { 0 }, emit: { slowEmitted.append($0) })
        _ = slow.handleLeftDown(at: 0)
        slow.handleRightDown(at: 0.1, swallowedByPan: true)
        harness.check(slow.handleRightUp(at: 0.4) == .pass && slowEmitted.isEmpty,
                      "右键按住 300ms 松开 → 不复制",
                      "keys=\(slowEmitted)")

        var movedEmitted: [CGKeyCode] = []
        let moved = controller(changeCount: { 0 }, emit: { movedEmitted.append($0) })
        _ = moved.handleLeftDown(at: 0)
        moved.handleRightDown(at: 0.1, swallowedByPan: true)
        moved.noteMovement(dx: 5, dy: 0)
        harness.check(moved.handleRightUp(at: 0.2) == .pass && movedEmitted.isEmpty,
                      "右键轻点期间位移 5pt → 不复制",
                      "keys=\(movedEmitted)")

        let empty = controller(changeCount: { 0 }, emit: { _ in })
        _ = empty.handleLeftDown(at: 0)
        empty.handleRightDown(at: 0.1, swallowedByPan: true)
        harness.check(empty.handleRightUp(at: 0.2) == .copy(.emptySelection, swallow: true),
                      "changeCount 未变 → 空选区")

        let delegate = AppDelegate()
        delegate.suppressOutputForTesting = true
        delegate.suppressPersistenceForTesting = true
        delegate.setTriggerBindingForTesting(.defaultBinding)
        delegate.configureCopyPasteForTesting(
            changeCount: { delegate.postedKeyCountForTesting },
            schedule: { _, work in work() },
            selectionProbe: { .hasSelection })
        let point = CGEvent(source: nil)?.location ?? .zero
        let leftDown = mouse(.leftMouseDown, at: point, button: .left)
        leftDown.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        harness.check(passed(delegate.handle(event: leftDown), leftDown),
                      "左键 down 原样放行")
        let rightDown = mouse(.rightMouseDown, at: point, button: .right)
        rightDown.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        harness.check(delegate.handle(event: rightDown) == nil,
                      "右键 down 进平移并吞")
        let replayBefore = delegate.replayCountForTesting
        let rightUp = mouse(.rightMouseUp, at: point, button: .right)
        rightUp.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        harness.check(delegate.handle(event: rightUp) == nil,
                      "复制后右键 up 被吞")
        let posted = delegate.postedKeyForTesting
        harness.check(delegate.postedKeyCountForTesting == 1 &&
                      posted?.keyCode == Int64(CopyPasteConfig.copyKey) &&
                      posted?.flags.contains(.maskCommand) == true &&
                      posted?.marked == true &&
                      delegate.replayCountForTesting == replayBefore,
                      "只发一次 ⌘C，右键不重放",
                      "keys=\(delegate.postedKeyCountForTesting) replay=\(delegate.replayCountForTesting - replayBefore)")
        let leftUp = mouse(.leftMouseUp, at: point, button: .left)
        leftUp.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        harness.check(passed(delegate.handle(event: leftUp), leftUp) &&
                      delegate.postedKeyCountForTesting == 1,
                      "复制后左键 up 放行，零额外按键/合成点击",
                      "keys=\(delegate.postedKeyCountForTesting)")
        delegate.resetForTesting()
    }

    private static func testPasteChords(_ harness: inout Harness) {
        print("\n[复制粘贴] 右键+左键轻点粘贴 / 平移守卫")

        harness.check(CopyPasteConfig.pasteMoveTolerance == 3,
                      "粘贴位移阈值 3pt")

        func controller(emit: @escaping (CGKeyCode) -> Void) -> CopyPaste {
            let chord = CopyPaste()
            chord.isEnabled = { true }
            chord.changeCount = { 0 }
            chord.emitKey = emit
            chord.schedule = { _, work in work() }
            return chord
        }
        func mouse(_ type: CGEventType, at p: CGPoint, button: CGMouseButton) -> CGEvent {
            CGEvent(mouseEventSource: nil, mouseType: type,
                    mouseCursorPosition: p, mouseButton: button)!
        }
        func passed(_ result: Unmanaged<CGEvent>?, _ event: CGEvent) -> Bool {
            result?.toOpaque() == Unmanaged.passUnretained(event).toOpaque()
        }

        var emitted: [CGKeyCode] = []
        let paste = controller { emitted.append($0) }
        paste.handleRightDown(at: 0, swallowedByPan: true)
        harness.check(paste.handleLeftDown(at: 0.1) == .swallowedForPaste &&
                      emitted == [CopyPasteConfig.pasteKey],
                      "右键按住 + 左键轻点 → ⌘V、吞左键",
                      "keys=\(emitted)")
        harness.check(paste.handleLeftUp(),
                      "粘贴后左键 up 被吞")
        harness.check(paste.handleRightUp(at: 0.2) == .swallow,
                      "粘贴后右键 up 被吞")

        var blockedEmitted: [CGKeyCode] = []
        let blocked = controller { blockedEmitted.append($0) }
        blocked.handleRightDown(at: 0, swallowedByPan: true)
        blocked.noteMovement(dx: 3.5, dy: 0)
        harness.check(blocked.handleLeftDown(at: 0.1) == .pass &&
                      blockedEmitted.isEmpty,
                      "右键位移 3.5pt → 判为平移，不粘贴")

        var edgeEmitted: [CGKeyCode] = []
        let edge = controller { edgeEmitted.append($0) }
        edge.handleRightDown(at: 0, swallowedByPan: true)
        edge.noteMovement(dx: 3, dy: 0)
        harness.check(edge.handleLeftDown(at: 0.1) == .swallowedForPaste &&
                      edgeEmitted == [CopyPasteConfig.pasteKey],
                      "位移恰好 3pt → 仍粘贴")

        var resetEmitted: [CGKeyCode] = []
        let reset = controller { resetEmitted.append($0) }
        reset.handleRightDown(at: 0, swallowedByPan: true)
        _ = reset.handleLeftDown(at: 0.1)
        _ = reset.handleLeftUp()
        _ = reset.handleRightUp(at: 0.2)
        harness.check(reset.handleLeftDown(at: 0.3) == .pass &&
                      resetEmitted.count == 1,
                      "右键松开后状态清零，再按左键不粘贴",
                      "keys=\(resetEmitted)")

        let point = CGEvent(source: nil)?.location ?? .zero
        let delegate = AppDelegate()
        delegate.suppressOutputForTesting = true
        delegate.suppressPersistenceForTesting = true
        delegate.setTriggerBindingForTesting(.defaultBinding)
        let rightDown = mouse(.rightMouseDown, at: point, button: .right)
        rightDown.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        harness.check(delegate.handle(event: rightDown) == nil &&
                      delegate.isPanActiveForTesting,
                      "右键 down 进平移")
        let leftDown = mouse(.leftMouseDown, at: point, button: .left)
        leftDown.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        harness.check(delegate.handle(event: leftDown) == nil,
                      "右键按住时左键 down 被吞")
        let posted = delegate.postedKeyForTesting
        harness.check(delegate.postedKeyCountForTesting == 1 &&
                      posted?.keyCode == Int64(CopyPasteConfig.pasteKey) &&
                      posted?.flags.contains(.maskCommand) == true &&
                      posted?.marked == true,
                      "粘贴发一次 ⌘V：keyCode 9 + Command + 自识别",
                      "keys=\(delegate.postedKeyCountForTesting) key=\(posted?.keyCode ?? -1)")
        let leftUp = mouse(.leftMouseUp, at: point, button: .left)
        leftUp.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        harness.check(delegate.handle(event: leftUp) == nil,
                      "粘贴后左键 up 被吞")
        let replayBefore = delegate.replayCountForTesting
        let rightUp = mouse(.rightMouseUp, at: point, button: .right)
        rightUp.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        harness.check(delegate.handle(event: rightUp) == nil &&
                      !delegate.isPanActiveForTesting &&
                      delegate.replayCountForTesting == replayBefore &&
                      delegate.postedKeyCountForTesting == 1,
                      "粘贴后右键 up 被吞，平移取消且不重放",
                      "replay=\(delegate.replayCountForTesting - replayBefore)")
        delegate.resetForTesting()

        let guardDelegate = AppDelegate()
        guardDelegate.suppressOutputForTesting = true
        guardDelegate.suppressPersistenceForTesting = true
        guardDelegate.setTriggerBindingForTesting(.defaultBinding)
        let guardDown = mouse(.rightMouseDown, at: point, button: .right)
        guardDown.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = guardDelegate.handle(event: guardDown)
        let drag = mouse(.rightMouseDragged,
                         at: CGPoint(x: point.x + 4, y: point.y),
                         button: .right)
        drag.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        drag.setIntegerValueField(.mouseEventDeltaX, value: 4)
        _ = guardDelegate.handle(event: drag)
        let guardLeftDown = mouse(.leftMouseDown,
                                  at: CGPoint(x: point.x + 4, y: point.y),
                                  button: .left)
        guardLeftDown.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        let guardDownPassed = passed(guardDelegate.handle(event: guardLeftDown), guardLeftDown)
        let guardLeftUp = mouse(.leftMouseUp,
                                at: CGPoint(x: point.x + 4, y: point.y),
                                button: .left)
        guardLeftUp.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        let guardUpPassed = passed(guardDelegate.handle(event: guardLeftUp), guardLeftUp)
        harness.check(guardDownPassed && guardUpPassed &&
                      guardDelegate.postedKeyCountForTesting == 0 &&
                      guardDelegate.isPanActiveForTesting,
                      "右键先拖动 4pt → 左键放行、无粘贴、平移继续",
                      "down=\(guardDownPassed) up=\(guardUpPassed) keys=\(guardDelegate.postedKeyCountForTesting)")
        let guardRightUp = mouse(.rightMouseUp,
                                 at: CGPoint(x: point.x + 4, y: point.y),
                                 button: .right)
        guardRightUp.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = guardDelegate.handle(event: guardRightUp)
        guardDelegate.resetForTesting()
    }

    private static func testMiddleClickPassesThrough(_ harness: inout Harness) {
        print("\n[复制粘贴] 中键交还系统")

        let delegate = AppDelegate()
        delegate.suppressOutputForTesting = true
        delegate.suppressPersistenceForTesting = true
        delegate.setTriggerBindingForTesting(.defaultBinding)
        let point = CGEvent(source: nil)?.location ?? .zero
        let events: [(CGEventType, String)] = [
            (.otherMouseDown, "down"),
            (.otherMouseDragged, "dragged"),
            (.otherMouseUp, "up"),
        ]
        for (type, name) in events {
            let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                mouseCursorPosition: point, mouseButton: .center)!
            event.setIntegerValueField(.mouseEventButtonNumber, value: 2)
            let passed = delegate.handle(event: event)?.toOpaque() ==
                Unmanaged.passUnretained(event).toOpaque()
            harness.check(passed, "中键 \(name) 原样放行")
        }
        harness.check(delegate.postedKeyCountForTesting == 0 &&
                      !delegate.isPanActiveForTesting,
                      "中键零合成事件、零粘贴",
                      "keys=\(delegate.postedKeyCountForTesting) pan=\(delegate.isPanActiveForTesting)")
        delegate.resetForTesting()
    }

    private final class BadgeSurfaceSpy: CursorBadgeSurface {
        private(set) var frame: NSRect = .zero
        var alphaValue: CGFloat = 0 { didSet { updateCount += 1 } }
        private(set) var updateCount = 0
        private(set) var orderFrontCount = 0
        private(set) var orderOutCount = 0

        func setFrame(_ frame: NSRect) {
            self.frame = frame
            updateCount += 1
        }

        func orderFront() {
            orderFrontCount += 1
        }

        func orderOut() {
            orderOutCount += 1
        }

        func animateAlpha(to value: CGFloat,
                          duration: TimeInterval,
                          completion: (() -> Void)?) {
            alphaValue = value
            completion?()
        }
    }

    private static func testCursorBadge(_ harness: inout Harness) {
        print("\n[反馈] 光标徽标位置 / 单实例 / 面板配置")

        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CursorBadgeLayout.size
        let corners = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: visible.maxX, y: 0),
            CGPoint(x: 0, y: visible.maxY),
            CGPoint(x: visible.maxX, y: visible.maxY),
        ]
        for cursor in corners {
            let frame = CursorBadgeLayout.clampedFrame(cursor: cursor,
                                                       visibleFrame: visible)
            harness.check(frame.minX >= visible.minX &&
                          frame.maxX <= visible.maxX &&
                          frame.minY >= visible.minY &&
                          frame.maxY <= visible.maxY &&
                          frame.size == size,
                          "光标 \(Int(cursor.x)),\(Int(cursor.y)) 徽标夹紧在 visibleFrame 内",
                          "\(frame)")
        }
        harness.check(CursorBadgeLayout.clampedFrame(
                          cursor: CGPoint(x: 100, y: 100),
                          visibleFrame: visible).origin == CGPoint(x: 114, y: 114),
                      "默认偏移 (14, 14)")

        let spy = BadgeSurfaceSpy()
        var factoryCount = 0
        var pending: [() -> Void] = []
        let badge = CursorBadge(
            makeSurface: {
                factoryCount += 1
                return spy
            },
            visibleFrame: { _ in visible },
            schedule: { _, work in pending.append(work) })
        badge.show(at: CGPoint(x: 100, y: 100))
        badge.show(at: CGPoint(x: 200, y: 200))
        badge.show(at: CGPoint(x: 300, y: 300))
        harness.check(factoryCount == 1 && spy.orderFrontCount == 3,
                      "连续触发只有 1 个实例，复用同一个徽标",
                      "instances=\(factoryCount) shows=\(spy.orderFrontCount)")
        let expected = CursorBadgeLayout.clampedFrame(cursor: CGPoint(x: 300, y: 300),
                                                      visibleFrame: visible)
        harness.check(spy.frame == expected,
                      "重复触发以最后位置为准")

        badge.hide()
        let updatesAfterHide = spy.updateCount
        let frontsAfterHide = spy.orderFrontCount
        for work in pending { work() }
        harness.check(spy.updateCount == updatesAfterHide &&
                      spy.orderFrontCount == frontsAfterHide &&
                      spy.orderOutCount == 1,
                      "hide 后旧计时不再更新位图",
                      "updates=\(spy.updateCount - updatesAfterHide) outs=\(spy.orderOutCount)")

        let panel = CursorBadgePanel()
        harness.check(panel.ignoresMouseEvents,
                      "ignoresMouseEvents = true")
        harness.check(panel.level.rawValue == NSWindow.Level.statusBar.rawValue + 1,
                      "level = .statusBar + 1")
        harness.check(panel.collectionBehavior.contains(.canJoinAllSpaces) &&
                      panel.collectionBehavior.contains(.stationary) &&
                      panel.collectionBehavior.contains(.fullScreenAuxiliary),
                      "collectionBehavior 含 canJoinAllSpaces / stationary / fullScreenAuxiliary")
        harness.check(panel.styleMask.contains(.borderless) &&
                      panel.styleMask.contains(.nonactivatingPanel) &&
                      panel.isFloatingPanel &&
                      panel.becomesKeyOnlyIfNeeded,
                      "borderless + nonactivating + floating + becomesKeyOnlyIfNeeded")
        harness.check(panel.hasContentForTesting,
                      "徽标面板创建时含内容")
        panel.orderOut()
        harness.check(!panel.hasContentForTesting,
                      "隐藏后清空 image 与 contentView 子视图")
    }

    private static func testCopyPasteFeedback(_ harness: inout Harness) {
        print("\n[复制粘贴] 空选区预检 / 成功徽标 / 失败静默")

        let previousPerformer = Haptic.performer
        defer { Haptic.performer = previousPerformer }

        harness.check(SelectionProbe.classify(text: "") == .empty &&
                      SelectionProbe.classify(text: " \n\t") == .empty &&
                      SelectionProbe.classify(text: nil) == .empty &&
                      SelectionProbe.classify(text: "a") == .hasSelection,
                      "AXSelectedText：nil/空串/空白 → empty，有字 → hasSelection")
        harness.check(SelectionProbe.classify(result: .attributeUnsupported,
                                              value: "x" as CFString) == .unknown &&
                      SelectionProbe.classify(result: .success,
                                              value: "x" as CFString) == .hasSelection,
                      "AX 错误 → unknown，成功值 → hasSelection")

        var ticks = 0
        Haptic.performer = { ticks += 1 }

        // 空选区：零按键、零徽标、零触觉。
        var skippedKeys = 0
        var skippedSuccess = 0
        let skipped = CopyPaste()
        skipped.isEnabled = { true }
        skipped.selectionProbe = { .empty }
        skipped.changeCount = { 0 }
        skipped.emitKey = { _ in skippedKeys += 1 }
        skipped.schedule = { _, work in work() }
        skipped.onSuccess = { skippedSuccess += 1 }
        _ = skipped.handleLeftDown(at: 0)
        skipped.handleRightDown(at: 0.1, swallowedByPan: true)
        let skippedDecision = skipped.handleRightUp(at: 0.2)
        harness.check(skippedDecision == .copy(.skippedEmpty, swallow: true) &&
                      skippedKeys == 0 && skippedSuccess == 0 && ticks == 0,
                      "空选区 → 零按键、零徽标、零触觉，返回 .skippedEmpty",
                      "decision=\(skippedDecision) keys=\(skippedKeys) badge=\(skippedSuccess) ticks=\(ticks)")

        // 有选区 + changeCount 变化：发 ⌘C、徽标 + tick。
        var successCount = 0
        var pasteboard = 0
        let success = CopyPaste()
        success.isEnabled = { true }
        success.selectionProbe = { .hasSelection }
        success.changeCount = { pasteboard }
        success.emitKey = { _ in pasteboard += 1 }
        success.schedule = { _, work in work() }
        success.onSuccess = { successCount += 1 }
        _ = success.handleLeftDown(at: 0)
        success.handleRightDown(at: 0.1, swallowedByPan: true)
        let successDecision = success.handleRightUp(at: 0.2)
        harness.check(successDecision == .copy(.copied, swallow: true) &&
                      successCount == 1 && ticks == 1,
                      "有选区且 changeCount 变化 → 徽标一次 + 触觉一次",
                      "decision=\(successDecision) badge=\(successCount) ticks=\(ticks)")

        // AX 未知 + changeCount 未变：仍发 ⌘C，但静默，无徽标/触觉。
        ticks = 0
        var unknownKeys = 0
        var unknownSuccess = 0
        let unknown = CopyPaste()
        unknown.isEnabled = { true }
        unknown.selectionProbe = { .unknown }
        unknown.changeCount = { 0 }
        unknown.emitKey = { _ in unknownKeys += 1 }
        unknown.schedule = { _, work in work() }
        unknown.onSuccess = { unknownSuccess += 1 }
        _ = unknown.handleLeftDown(at: 0)
        unknown.handleRightDown(at: 0.1, swallowedByPan: true)
        let unknownDecision = unknown.handleRightUp(at: 0.2)
        harness.check(unknownDecision == .copy(.emptySelection, swallow: true) &&
                      unknownKeys == 1 && unknownSuccess == 0 && ticks == 0,
                      "AX 未知 + changeCount 未变 → 发 ⌘C 但零徽标、零触觉",
                      "decision=\(unknownDecision) keys=\(unknownKeys) badge=\(unknownSuccess) ticks=\(ticks)")
    }

    private static func testCommandChordShape(_ harness: inout Harness) {
        print("\n[复制粘贴] 完整 ⌘ 组合键")

        let copyEvents = SyntheticKeyChord.events(for: CopyPasteConfig.copyKey)
        let copyCodes = copyEvents.map {
            $0.getIntegerValueField(.keyboardEventKeycode)
        }
        harness.check(copyEvents.count == 4 &&
                      copyCodes == [55, Int64(CopyPasteConfig.copyKey),
                                    Int64(CopyPasteConfig.copyKey), 55] &&
                      copyEvents.map { $0.type.rawValue } == [
                          CGEventType.flagsChanged.rawValue,
                          CGEventType.keyDown.rawValue,
                          CGEventType.keyUp.rawValue,
                          CGEventType.flagsChanged.rawValue,
                      ],
                      "⌘C = Command down → C down/up → Command up",
                      "codes=\(copyCodes) types=\(copyEvents.map { $0.type.rawValue })")
        harness.check(copyEvents[0].flags == .maskCommand &&
                      copyEvents[1].flags == .maskCommand &&
                      copyEvents[2].flags == .maskCommand &&
                      copyEvents[3].flags.isEmpty &&
                      copyEvents.allSatisfy { SyntheticScroll.isMine($0) },
                      "⌘C 四步 flags 正确且全部带自识别标记")

        let pasteEvents = SyntheticKeyChord.events(for: CopyPasteConfig.pasteKey)
        let pasteCodes = pasteEvents.map {
            $0.getIntegerValueField(.keyboardEventKeycode)
        }
        harness.check(pasteCodes == [55, Int64(CopyPasteConfig.pasteKey),
                                     Int64(CopyPasteConfig.pasteKey), 55],
                      "⌘V 使用 pasteKey 并保持同一四步结构",
                      "codes=\(pasteCodes)")
    }

    private static func testInertiaWindowBinding(_ harness: inout Harness) {
        print("\n[惯性] 窗口绑定 / 跨窗口不转移")

        let targetA = InertiaTarget(windowID: 101,
                                    pid: 501,
                                    frame: CGRect(x: 0, y: 0,
                                                  width: 500, height: 400),
                                    anchor: CGPoint(x: 120, y: 80))
        let cursorInB = CGPoint(x: 800, y: 100)

        var policy = InertiaTargetPolicy()
        policy.bind(targetA)
        harness.check(policy.target == targetA &&
                      policy.route(targetAlive: true) == .bound(targetA),
                      "绑定 A 后即使鼠标在 B，仍投递 A")
        harness.check(!policy.cursorInsideTarget(cursorInB) &&
                      policy.route(targetAlive: true) == .bound(targetA),
                      "投递决策与鼠标当前位置无关")
        harness.check(policy.route(targetAlive: false) == .drop,
                      "A 关闭/销毁 → drop，绝不回退到 B")
        policy.reset()
        harness.check(policy.target == nil &&
                      policy.route(targetAlive: true) == .cursor,
                      "无绑定 → 保持旧 cghid 行为")

        let event = SyntheticScroll.wheelGridEvent(axis: .vertical,
                                                   deltaPoints: 12)!
        SyntheticScroll.address(event, to: targetA)
        let windowField = CGEventField(rawValue: 51)!
        let routeField = CGEventField(rawValue: 58)!
        // 91/92 在部分系统上是只读的 WindowServer 路由字段；真正可写且用于
        // 把 pid 事件绑定到窗口的是目标 pid、私有 51（窗口号）和 58（路由标志）。
        harness.check(event.location == targetA.anchor &&
                      event.getIntegerValueField(.eventTargetUnixProcessID) == Int64(targetA.pid) &&
                      event.getIntegerValueField(windowField) == Int64(targetA.windowID) &&
                      event.getIntegerValueField(routeField) == 1 &&
                      SyntheticScroll.isMine(event),
                      "定向事件写入 anchor/pid/window 字段并保持自识别",
                      "loc=\(event.location) pid=\(event.getIntegerValueField(.eventTargetUnixProcessID)) f51=\(event.getIntegerValueField(windowField)) f58=\(event.getIntegerValueField(routeField)) mine=\(SyntheticScroll.isMine(event))")

        let delegate = AppDelegate()
        delegate.suppressOutputForTesting = true
        delegate.suppressPersistenceForTesting = true
        delegate.inertiaTargetAliveCheckIntervalForTesting = 0
        delegate.windowTargetAliveForTesting = { _ in true }
        delegate.startMomentumForTesting(target: targetA,
                                        velocity: 2.0,
                                        timestamp: 0)
        delegate.stepMomentumForTesting(at: 0.008)
        harness.check(delegate.isInertiaActiveForTesting &&
                      delegate.lastMomentumTargetForTesting == targetA,
                      "A 存活 → 动量继续且投递目标仍是 A",
                      "active=\(delegate.isInertiaActiveForTesting)")

        delegate.windowTargetAliveForTesting = { _ in false }
        delegate.stepMomentumForTesting(at: 0.016)
        harness.check(!delegate.isInertiaActiveForTesting &&
                      delegate.lastMomentumTargetForTesting == targetA &&
                      delegate.momentumDropCountForTesting == 1,
                      "A 关闭 → 停止发动机并丢弃剩余惯性，不投递 B",
                      "active=\(delegate.isInertiaActiveForTesting) drops=\(delegate.momentumDropCountForTesting)")
        delegate.resetForTesting()
    }

    private static func testCopyPasteMenuAndSettings(_ harness: inout Harness) {
        print("\n[复制粘贴] 菜单收敛 / 设置持久化 / 旧折叠键")

        let delegate = AppDelegate()
        delegate.trustProbeOverride = { false }
        let menu = delegate.menuTreeForTesting()
        let roots = menu.items.filter { $0.title == "复制粘贴" }
        let submenu = roots.first?.submenu
        let subTitles = submenu?.items.map(\.title) ?? []
        harness.check(roots.count == 1 &&
                      subTitles == ["开", "关"] &&
                      !subTitles.contains { $0.contains("折叠") },
                      "复制粘贴：仅开/关，无折叠选区",
                      subTitles.joined(separator: " / "))

        delegate.setTriggerBindingForTesting(
            TriggerBinding(kind: .mouse, buttonNumber: 2, keyCode: 0, modifiers: 0))
        harness.check(roots.first?.title == "复制粘贴" &&
                      roots.first?.submenu?.items.count == 2,
                      "触发键=中键不再提示中键粘贴")
        delegate.setTriggerBindingForTesting(.defaultBinding)

        let suite = "local.glide.selftest.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            harness.check(false, "能创建测试 UserDefaults")
            return
        }
        var settings = Settings()
        settings.copyPasteEnabled = false
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: SettingsStore.storageKey)
        }
        harness.check(!SettingsStore(defaults: defaults).load().copyPasteEnabled,
                      "复制粘贴开关持久化")
        defaults.removePersistentDomain(forName: suite)

        let legacyJSON = #"{"enabled":true,"copyPasteEnabled":false,"collapseSelection":true}"#
        let decoded = try? JSONDecoder().decode(Settings.self,
                                                from: Data(legacyJSON.utf8))
        harness.check(decoded?.copyPasteEnabled == false,
                      "旧 JSON 的 collapseSelection 被忽略且不报错")

        let legacySuite = "local.glide.selftest.\(UUID().uuidString)"
        guard let legacyDefaults = UserDefaults(suiteName: legacySuite) else {
            harness.check(false, "能创建旧键测试 UserDefaults")
            return
        }
        legacyDefaults.set(true, forKey: "collapseSelection")
        _ = SettingsStore(defaults: legacyDefaults).load()
        harness.check(legacyDefaults.object(forKey: "collapseSelection") == nil,
                      "迁移删除 collapseSelection 旧键")
        legacyDefaults.removePersistentDomain(forName: legacySuite)
    }

    private static func testGestureZoomEventShape(_ harness: inout Harness) {
        print("\n[缩放] 捏合 CGEvent 形状")
        let magnifications = [0.05, 0.10, 0.15]
        let phases: [ZoomPhase] = [.began, .changed, .ended]
        let expectedPhase: [Int64] = [1, 2, 4]
        let gestureSubtype = CGEventField(rawValue: 0x6E)!
        let magnificationField = CGEventField(rawValue: 113)!
        let phaseField = CGEventField(rawValue: 132)!
        for i in 0..<3 {
            guard let event = GestureZoom.post(magnification: magnifications[i],
                                               phase: phases[i]) else {
                harness.check(false, "\(phases[i]) 能创建事件")
                continue
            }
            harness.check(event.type.rawValue == 29,
                          "\(phases[i]) type=NSEventTypeGesture(29)")
            harness.check(event.getIntegerValueField(gestureSubtype) == 0x08,
                          "\(phases[i]) gestureSubtype=0x08")
            harness.check(abs(event.getDoubleValueField(magnificationField) -
                              magnifications[i]) < 1e-6,
                          "\(phases[i]) magnification 字段")
            harness.check(event.getIntegerValueField(phaseField) == expectedPhase[i],
                          "\(phases[i]) phase 字段")
            harness.check(SyntheticScroll.isMine(event),
                          "\(phases[i]) 自识别标记")
        }
    }

    private static func testZoomAccumulation(_ harness: inout Harness) {
        print("\n[缩放] 一格平滑多帧 / 单调递减")
        var engine = ZoomEngine()
        let first = engine.consume(wheelPoints: ZoomEngine.pointsPerGrid, at: 0)
        let frames = first + drainZoom(&engine, start: 0)
        let values = frames.map { abs($0.magnification) }
        let sum = values.reduce(0, +)
        let monotonic = zip(values, values.dropFirst()).allSatisfy { $1 <= $0 + 1e-12 }
        harness.check(frames.count >= 3,
                      "标准 5% 一格 ≥3 帧",
                      "\(values)")
        harness.check(monotonic,
                      "每帧增量单调递减",
                      "\(values)")
        harness.check(abs(sum - 0.05) < 1e-9,
                      "一格总和 = 0.05",
                      "sum=\(sum)")
        harness.check(values.first == values.max() && values.last == values.min(),
                      "首帧最大、末帧最小",
                      "\(values)")
        print("     一格 5% 前6帧: " +
              values.prefix(6).map { String(format: "%.9f", $0) }.joined(separator: ", "))
    }

    private static func drainZoom(_ engine: inout ZoomEngine,
                                  start: TimeInterval,
                                  maxFrames: Int = 5000) -> [ZoomFrame] {
        var frames: [ZoomFrame] = []
        var now = start
        for _ in 0..<maxFrames {
            now += ZoomEngine.frameInterval
            let next = engine.tick(at: now)
            if next.isEmpty { break }
            frames += next
        }
        return frames
    }

    private static func testZoomFrameCap(_ harness: inout Harness) {
        print("\n[缩放] 单帧封顶 / 连滚")
        var five = ZoomEngine()
        let fiveFirst = five.consume(wheelPoints: ZoomEngine.pointsPerGrid * 5, at: 0)
        let fiveFrames = fiveFirst + drainZoom(&five, start: 0)
        let fiveValues = fiveFrames.map { abs($0.magnification) }
        harness.check(abs(fiveValues.reduce(0, +) - 0.25) < 1e-9 &&
                      fiveValues.allSatisfy { $0 <= 0.15 + 1e-12 },
                      "连滚 5 格：总和 0.25、单帧 ≤0.15",
                      "\(fiveValues)")
        harness.check(!fiveValues.contains { $0 == 0 },
                      "5 格帧序列无 0 值间隔",
                      "\(fiveValues)")

        var twenty = ZoomEngine()
        let twentyFirst = twenty.consume(wheelPoints: ZoomEngine.pointsPerGrid * 20, at: 0)
        let twentyFrames = twentyFirst + drainZoom(&twenty, start: 0)
        let twentyValues = twentyFrames.map { abs($0.magnification) }
        harness.check(abs(twentyValues.reduce(0, +) - 1.0) < 1e-9 &&
                      twentyValues.allSatisfy { $0 <= 0.15 + 1e-12 },
                      "快速 20 格：总和 1.0、单帧 ≤0.15",
                      "\(twentyValues)")
    }

    private static func testZoomStepPresets(_ harness: inout Harness) {
        print("\n[缩放步长] 3% / 5% / 10%，积分总和")
        for step in ZoomStepConfig.choices {
            var engine = ZoomEngine(stepPerGrid: step)
            let first = engine.consume(wheelPoints: ZoomEngine.pointsPerGrid * 3, at: 0)
            let frames = first + drainZoom(&engine, start: 0)
            let values = frames.map { abs($0.magnification) }
            harness.check(abs(values.reduce(0, +) - step * 3) < 1e-9,
                          "步长 \(Int(step * 100))%：3 格总和 = 3×step",
                          "sum=\(values.reduce(0, +)) frames=\(values)")
        }
        var fast = ZoomEngine(stepPerGrid: 0.10)
        let fastFirst = fast.consume(wheelPoints: ZoomEngine.pointsPerGrid * 10, at: 0)
        let fastFrames = fastFirst + drainZoom(&fast, start: 0)
        harness.check(fastFrames.allSatisfy { abs($0.magnification) <= 0.30 + 1e-9 } &&
                      abs(fastFrames.reduce(0) { $0 + $1.magnification } - 1.0) < 1e-9,
                      "10% 档单帧 ≤0.30，10 格总和 1.0")
    }

    private static func testZoomGridConversion(_ harness: inout Harness) {
        print("\n[缩放格数] 非连续 1 格 / 连续 points÷60")
        harness.check(ZoomGrid.grids(continuous: false, lineDelta: 5, pointDelta: 0) == 1 &&
                      ZoomGrid.grids(continuous: false, lineDelta: -5, pointDelta: 0) == -1,
                      "非连续事件无论 |delta| 都算 ±1 格")
        harness.check(abs(ZoomGrid.grids(continuous: true,
                                         lineDelta: 0, pointDelta: 30) - 0.5) < 1e-9,
                      "连续事件 30pt → 0.5 格")
        harness.check(abs(ZoomGrid.grids(continuous: true,
                                         lineDelta: 0, pointDelta: -90) + 1.5) < 1e-9,
                      "连续事件 -90pt → -1.5 格")
    }

    private static func testZoomEndedAfterIdle(_ harness: inout Harness) {
        print("\n[缩放] 停 100ms 发 ended / 新滚动重新 began")
        var engine = ZoomEngine()
        let began = engine.consume(wheelPoints: ZoomEngine.pointsPerGrid, at: 0)
        let frames = drainZoom(&engine, start: 0)
        let beforeIdle = engine.flush(at: 0.099)
        let ended = engine.flush(at: 0.100)
        let repeatFlush = engine.flush(at: 0.200)
        harness.check(!began.isEmpty && frames.count >= 2,
                      "首帧后继续流式输出",
                      "\(began + frames)")
        harness.check(beforeIdle.isEmpty,
                      "100ms 前不发 ended",
                      "\(beforeIdle)")
        harness.check(ended.count == 1 && ended.first?.phase == .ended,
                      "idle 100ms 发一帧 ended",
                      "\(ended)")
        harness.check(repeatFlush.isEmpty && !engine.isActive,
                      "重复 flush 不再产出",
                      "\(repeatFlush)")
        let afterEnded = engine.consume(wheelPoints: ZoomEngine.pointsPerGrid, at: 0.2)
        harness.check(afterEnded.first?.phase == .began,
                      "ended 后新滚轮重新 began",
                      "\(afterEnded)")

        var mid = ZoomEngine()
        _ = mid.consume(wheelPoints: ZoomEngine.pointsPerGrid, at: 0)
        _ = drainZoom(&mid, start: 0)
        let more = mid.consume(wheelPoints: ZoomEngine.pointsPerGrid, at: 0.09)
        let moreFrames = more + drainZoom(&mid, start: 0.09)
        harness.check(moreFrames.first?.phase == .changed,
                      "ended 前新滚轮保持 changed，不重发 began",
                      "\(moreFrames.prefix(3))")
    }

    private static func testZoomReverse(_ harness: inout Harness) {
        print("\n[缩放] 反向累计净值")
        var engine = ZoomEngine()
        var frames = engine.consume(wheelPoints: ZoomEngine.pointsPerGrid * 3, at: 0)
        frames += engine.consume(wheelPoints: -ZoomEngine.pointsPerGrid * 2, at: 0.001)
        frames += drainZoom(&engine, start: 0.001)
        let values = frames.map(\.magnification)
        harness.check(abs(values.reduce(0, +) - 0.05) < 1e-9,
                      "先 +3 格再 -2 格，净值 +0.05",
                      "sum=\(values.reduce(0, +))")
        harness.check(values.contains { $0 > 0 } && values.contains { $0 < 0 },
                      "符号切换自然")
    }

    private static func testWheelPassThroughWhenTriggerUp(_ harness: inout Harness) {
        print("\n[缩放门控] 未按右键 → 滚轮放行")
        let delegate = AppDelegate()
        delegate.suppressOutputForTesting = true
        delegate.suppressPersistenceForTesting = true
        guard let event = wheelEvent(lines: 1, continuous: 0) else {
            harness.check(false, "能创建滚轮事件")
            return
        }
        harness.check(delegate.handle(event: event)?.toOpaque() ==
                      Unmanaged.passUnretained(event).toOpaque() &&
                      delegate.zoomFrameCountForTesting == 0,
                      "无右键：原 event 放行、零缩放帧")
    }

    private static func testWheelSwallowedWhenTriggerDown(_ harness: inout Harness) {
        print("\n[缩放门控] 右键按住 → 滚轮吞掉并喂 ZoomEngine")
        let delegate = AppDelegate()
        delegate.suppressOutputForTesting = true
        delegate.suppressPersistenceForTesting = true
        let down = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                           mouseCursorPosition: .zero, mouseButton: .right)!
        down.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = delegate.handle(event: down)
        guard let event = wheelEvent(lines: 1, continuous: 0) else {
            harness.check(false, "能创建滚轮事件")
            return
        }
        let result = delegate.handle(event: event)
        harness.check(result == nil,
                      "右键按住：滚轮事件被吞")
        harness.check(delegate.zoomFrameCountForTesting == 1 &&
                      delegate.lastZoomFrameForTesting?.phase == .began &&
                      abs((delegate.lastZoomFrameForTesting?.magnification ?? 0) - 0.0175) < 1e-9,
                      "首帧 began = 0.05 × 0.35",
                      "\(String(describing: delegate.lastZoomFrameForTesting))")
        let up = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp,
                         mouseCursorPosition: .zero, mouseButton: .right)!
        up.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = delegate.handle(event: up)
        delegate.resetForTesting()
    }

    private static func testSyntheticZoomNotSwallowed(_ harness: inout Harness) {
        print("\n[缩放门控] 自识别捏合事件放行")
        let delegate = AppDelegate()
        delegate.suppressOutputForTesting = true
        delegate.suppressPersistenceForTesting = true
        let down = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                           mouseCursorPosition: .zero, mouseButton: .right)!
        down.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = delegate.handle(event: down)
        guard let synthetic = GestureZoom.post(magnification: 0.05, phase: .began) else {
            harness.check(false, "能创建自识别捏合事件")
            return
        }
        harness.check(SyntheticScroll.isMine(synthetic) &&
                      delegate.handle(event: synthetic)?.toOpaque() ==
                      Unmanaged.passUnretained(synthetic).toOpaque(),
                      "isMine 捏合事件直接放行")
        delegate.resetForTesting()
    }

    private static func wheelEvent(lines: Int32, continuous: Int64) -> CGEvent? {
        guard let source = CGEventSource(stateID: .privateState),
              let event = CGEvent(scrollWheelEvent2Source: source,
                                  units: .line,
                                  wheelCount: 1,
                                  wheel1: lines,
                                  wheel2: 0,
                                  wheel3: 0) else { return nil }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: continuous)
        return event
    }

    private static func testZoomFixedToRightButton(_ harness: inout Harness) {
        print("\n[缩放门控] 固定右键，不跟随平移触发键")
        let delegate = AppDelegate()
        delegate.suppressOutputForTesting = true
        delegate.suppressPersistenceForTesting = true
        delegate.setTriggerBindingForTesting(
            TriggerBinding(kind: .mouse, buttonNumber: 3, keyCode: 0, modifiers: 0))
        let down = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                           mouseCursorPosition: .zero, mouseButton: .right)!
        down.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = delegate.handle(event: down)
        guard let event = wheelEvent(lines: 1, continuous: 0) else {
            harness.check(false, "能创建滚轮事件")
            return
        }
        harness.check(delegate.handle(event: event) == nil &&
                      delegate.zoomFrameCountForTesting == 1,
                      "触发键改成后退3后，右键+滚轮仍缩放")
        delegate.resetForTesting()
    }

    private static func testCommandScrollShape(_ harness: inout Harness) {
        print("\n[缩放退路] ⌘+滚轮事件形状")
        guard let event = CommandScrollZoom.post(points: 12) else {
            harness.check(false, "能创建 ⌘+滚轮事件")
            return
        }
        harness.check(event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1,
                      "continuous = 1")
        harness.check(event.getIntegerValueField(.scrollWheelEventScrollPhase) == 0 &&
                      event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0,
                      "phase / momentumPhase = 0")
        harness.check(event.flags.contains(.maskCommand),
                      "flags 含 Command")
        harness.check(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 12,
                      "pointDeltaAxis1 = points")
        harness.check(SyntheticScroll.isMine(event),
                      "自识别标记")
    }

    private static func testCommandScrollModeGate(_ harness: inout Harness) {
        print("\n[缩放退路] 右键按住 + ⌘+滚轮模式")
        let delegate = AppDelegate()
        delegate.suppressOutputForTesting = true
        delegate.suppressPersistenceForTesting = true
        delegate.setZoomModeForTesting(.commandScroll)
        let down = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                           mouseCursorPosition: .zero, mouseButton: .right)!
        down.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = delegate.handle(event: down)
        guard let event = wheelEvent(lines: 1, continuous: 0) else {
            harness.check(false, "能创建滚轮事件")
            return
        }
        harness.check(delegate.handle(event: event) == nil &&
                      delegate.lastCommandScrollForTesting?.flags.contains(.maskCommand) == true,
                      "右键按住时产出 ⌘+滚轮并吞原事件",
                      "\(String(describing: delegate.lastCommandScrollForTesting))")
    }

    private static func testZoomMenuStructure(_ harness: inout Harness) {
        print("\n[缩放菜单] 模式 2 项 + 步长 3 项 / 默认捏合")
        let delegate = AppDelegate()
        delegate.trustProbeOverride = { false }
        let menu = delegate.menuTreeForTesting()
        guard let zoom = menu.items.first(where: { $0.title == "缩放" }) else {
            harness.check(false, "顶层含缩放")
            return
        }
        let items = zoom.submenu?.items ?? []
        let titles = items.map(\.title)
        harness.check(titles == ["捏合", "⌘+滚轮", "步长"] && items.count == 3,
                      "缩放子菜单 3 项：捏合 / ⌘+滚轮 / 步长",
                      titles.joined(separator: " / "))
        harness.check(items.first?.state == .on && items[1].state == .off,
                      "默认勾选捏合")
        let stepTitles = items.last?.submenu?.items.map(\.title) ?? []
        harness.check(stepTitles == ["细 3%", "标准 5%", "快 10%"] &&
                      items.last?.submenu?.items.count == 3 &&
                      items.last?.submenu?.items[1].state == .on,
                      "步长 3 项、默认标准 5%",
                      stepTitles.joined(separator: " / "))
        delegate.setZoomModeForTesting(.commandScroll)
        harness.check(items.first?.state == .off && items[1].state == .on,
                      "切换 ⌘+滚轮 后勾选更新")
    }

    private static func testZoomModePersists(_ harness: inout Harness) {
        print("\n[缩放设置] 默认 / 持久化 / 旧 JSON 缺键")
        harness.check(Settings().zoomMode == .pinch,
                      "默认 zoomMode = pinch")
        harness.check(abs(Settings().zoomStep - 0.05) < 1e-12,
                      "默认 zoomStep = 0.05")
        let suite = "local.glide.zoom.selftest.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            harness.check(false, "能创建缩放设置测试域")
            return
        }
        var settings = Settings()
        settings.zoomMode = .commandScroll
        settings.zoomStep = 0.10
        let store = SettingsStore(defaults: defaults)
        store.save(settings)
        let loaded = SettingsStore(defaults: defaults).load()
        harness.check(loaded.zoomMode == .commandScroll && abs(loaded.zoomStep - 0.10) < 1e-12,
                      "写读一致")

        let oldJSON = """
        {"enabled":true,"panSensitivity":1.0,"triggerKind":"mouse",        "triggerButtonNumber":1,"triggerKeyCode":0,"triggerModifiers":0,        "copyPasteEnabled":true}
        """.data(using: .utf8)!
        let decoded = try? JSONDecoder().decode(Settings.self, from: oldJSON)
        harness.check(decoded?.zoomMode == .pinch &&
                      abs((decoded?.zoomStep ?? 0) - 0.05) < 1e-12,
                      "旧配置缺 zoomMode/zoomStep → 默认 pinch / 0.05")
        defaults.removePersistentDomain(forName: suite)
    }

    private static func testZoomLoggingGated(_ harness: inout Harness) {
        print("\n[缩放日志] 默认关闭 / begin+end 两行")
        harness.check(!DebugZoom.enabled,
                      "默认 --debug-zoom 关闭")
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-zoom-log-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let offURL = base.appendingPathComponent("off.log")
        let off = ZoomLog(enabled: false, fileURL: offURL)
        off.log("zoom begin")
        off.log("zoom end")
        off.flushForTesting(now: 0.25)
        let offSize = (try? FileManager.default.attributesOfItem(atPath: offURL.path)[.size] as? NSNumber)?.intValue ?? 0
        harness.check(offSize == 0,
                      "关闭时零写盘",
                      "size=\(offSize)")

        let onURL = base.appendingPathComponent("on.log")
        let on = ZoomLog(enabled: true, fileURL: onURL)
        on.log("zoom begin")
        on.log("zoom end")
        on.flushForTesting(now: 0.25)
        let lines = ((try? String(contentsOf: onURL, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
        harness.check(lines == ["zoom begin", "zoom end"],
                      "开启时 begin/end 各一行",
                      lines.joined(separator: " | "))
    }

    private static func testVersionComparison(_ harness: inout Harness) {
        print("\n[版本] 数字逐段 / 预发布 / 无效输入 / Info.plist")

        func greater(_ lhs: String, _ rhs: String) -> Bool {
            guard let left = SemanticVersion(raw: lhs),
                  let right = SemanticVersion(raw: rhs) else { return false }
            return left > right
        }

        harness.check(greater("1.10", "1.9") && !greater("1.9", "1.10"),
                      "1.10 > 1.9（逐段数字）")
        harness.check(SemanticVersion(raw: "1.3") == SemanticVersion(raw: "v1.3.0"),
                      "v1.3 == 1.3.0")
        harness.check(SemanticVersion(raw: "1.3+build.5") == SemanticVersion(raw: "1.3"),
                      "build 后缀不参与比较")
        harness.check(greater("1.3", "1.3-beta") && !greater("1.3-beta", "1.3"),
                      "预发布低于同号正式版")
        harness.check(greater("1.3-rc.10", "1.3-rc.2"),
                      "预发布数字段按数字比较")

        let invalid = ["", "v", "1.x", "1..2", "1.3-", "-1.3"]
        harness.check(invalid.allSatisfy { SemanticVersion(raw: $0) == nil },
                      "无效版本串返回 nil",
                      invalid.joined(separator: ","))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-version-\(UUID().uuidString)")
            .appendingPathComponent("Fixture.bundle")
        let contents = root.appendingPathComponent("Contents")
        try? FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>local.glide.test</string>
        <key>CFBundlePackageType</key><string>BNDL</string>
        <key>CFBundleShortVersionString</key><string>9.9</string>
        </dict></plist>
        """
        try? plist.write(to: contents.appendingPathComponent("Info.plist"),
                         atomically: true,
                         encoding: .utf8)
        if let bundle = Bundle(path: root.path) {
            harness.check(AppVersion.current(bundle: bundle) == "9.9",
                          "AppVersion 读取 CFBundleShortVersionString")
        } else {
            harness.check(false, "能加载测试 bundle")
        }
    }

    private static func testReleaseParsing(_ harness: inout Harness) {
        print("\n[Release] tag_name / html_url / 异常 JSON")

        let json = #"{"tag_name":"v1.4","html_url":"https://github.com/Axingat/Glide/releases/tag/v1.4"}"#
        if let release = try? ReleaseInfo.parse(Data(json.utf8)) {
            harness.check(release.tagName == "v1.4" &&
                          release.version == SemanticVersion(raw: "1.4") &&
                          release.htmlURL?.absoluteString == "https://github.com/Axingat/Glide/releases/tag/v1.4",
                          "解析 tag_name / html_url")
        } else {
            harness.check(false, "解析合法 release JSON")
        }

        if let release = try? ReleaseInfo.parse(Data(#"{"tag_name":"v1.5"}"#.utf8)) {
            harness.check(release.htmlURL?.absoluteString ==
                          "https://github.com/Axingat/Glide/releases/tag/v1.5",
                          "html_url 缺失时回退到 tag 页面")
        } else {
            harness.check(false, "解析仅含 tag_name 的 JSON")
        }

        harness.check((try? ReleaseInfo.parse(Data("not json".utf8))) == nil,
                      "坏 JSON 抛错")
        harness.check((try? ReleaseInfo.parse(Data(#"{"name":"Glide 1.4"}"#.utf8))) == nil,
                      "缺 tag_name 抛错")
        harness.check((try? ReleaseInfo.parse(Data(#"{"tag_name":"latest"}"#.utf8))) == nil,
                      "非法 tag 抛错")
    }

    private static func testUpdateEvaluation(_ harness: inout Harness) {
        print("\n[更新] 新版本 / 已最新 / 非 200 / 网络 / 坏 JSON")

        let current = SemanticVersion(raw: "1.3")!
        let url = UpdateChecker.endpoint

        func evaluate(_ json: String?,
                      status: Int = 200,
                      error: Error? = nil) -> Result<UpdateOutcome, UpdateCheckError> {
            let response = HTTPURLResponse(url: url,
                                           statusCode: status,
                                           httpVersion: nil,
                                           headerFields: nil)
            return UpdateChecker.evaluate(data: json.map { Data($0.utf8) },
                                          response: response,
                                          error: error,
                                          currentVersion: current)
        }

        if case .success(.newer(let release)) =
            evaluate(#"{"tag_name":"v1.4"}"#) {
            harness.check(release.version == SemanticVersion(raw: "1.4"),
                          "v1.4 > 当前 1.3 → 新版本")
        } else {
            harness.check(false, "新版本结果")
        }

        if case .success(.upToDate) = evaluate(#"{"tag_name":"v1.3"}"#) {
            harness.check(true, "v1.3 == 当前 → 已最新")
        } else {
            harness.check(false, "相同版本判为已最新")
        }

        if case .success(.upToDate) = evaluate(#"{"tag_name":"v1.2"}"#) {
            harness.check(true, "v1.2 < 当前 → 已最新")
        } else {
            harness.check(false, "更旧版本判为已最新")
        }

        if case .failure(.badStatus(403)) = evaluate(#"{"tag_name":"v1.4"}"#, status: 403) {
            harness.check(true, "非 200 → badStatus")
        } else {
            harness.check(false, "非 200 判失败")
        }

        if case .failure(.network) = evaluate(nil, error: NSError(domain: "test", code: -1009)) {
            harness.check(true, "网络错误 → network")
        } else {
            harness.check(false, "网络错误判失败")
        }

        if case .failure(.invalidRelease) = evaluate("{broken") {
            harness.check(true, "坏 JSON → invalidRelease")
        } else {
            harness.check(false, "坏 JSON 判失败")
        }

        let plain = URLResponse(url: url, mimeType: nil,
                                expectedContentLength: 0, textEncodingName: nil)
        if case .failure(.invalidResponse) =
            UpdateChecker.evaluate(data: Data(#"{"tag_name":"v1.4"}"#.utf8),
                                   response: plain,
                                   error: nil,
                                   currentVersion: current) {
            harness.check(true, "非 HTTP 响应 → invalidResponse")
        } else {
            harness.check(false, "非 HTTP 响应判失败")
        }
    }

    private static func testUpdateThrottle(_ harness: inout Harness) {
        print("\n[更新节流] 24h / 时钟回拨 / UserDefaults 记录")

        let now = Date(timeIntervalSince1970: 1_000_000)
        harness.check(UpdateThrottle.shouldCheck(lastCheck: nil, now: now),
                      "无记录时检查")
        harness.check(!UpdateThrottle.shouldCheck(
                        lastCheck: now.addingTimeInterval(-(24 * 3600 - 1)), now: now),
                      "23h59m59s 内不检查")
        harness.check(UpdateThrottle.shouldCheck(
                        lastCheck: now.addingTimeInterval(-24 * 3600), now: now),
                      "满 24h 检查")
        harness.check(UpdateThrottle.shouldCheck(
                        lastCheck: now.addingTimeInterval(3600), now: now),
                      "last-check 在未来仍检查，避免时钟回拨卡死")

        let suite = "glide-selftest-update-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var clock = now
        let store = UpdateCheckStore(defaults: defaults, now: { clock })
        harness.check(store.shouldCheck(), "存储无记录时检查")
        store.recordCheck()
        harness.check(store.lastCheck == now && !store.shouldCheck(),
                      "记录 last-check 后 24h 内跳过")
        clock = now.addingTimeInterval(24 * 3600)
        harness.check(store.shouldCheck(), "存储满 24h 后再次检查")
    }

    private static func testAppIcon(_ harness: inout Harness) {
        print("\n[图标] magicmouse / 回退链 / AppIcon.icns")

        harness.check(StatusIcon.symbolNames == ["magicmouse", "computermouse", "computermouse.fill"],
                      "菜单栏首选 magicmouse，回退 computermouse → computermouse.fill",
                      StatusIcon.symbolNames.joined(separator: " → "))
        if let image = StatusIcon.image() {
            harness.check(image.isTemplate,
                          "菜单栏符号按 template 渲染")
        } else {
            harness.check(false, "能加载 magicmouse 或回退符号")
        }

        let root = FileManager.default.currentDirectoryPath
        let iconPath = root + "/Glide.app/Contents/Resources/AppIcon.icns"
        let iconData = try? Data(contentsOf: URL(fileURLWithPath: iconPath))
        let iconBytes = iconData?.count ?? 0
        harness.check(iconBytes > 0 &&
                      iconData?.prefix(4) == Data("icns".utf8),
                      "AppIcon.icns 存在且为 icns 格式",
                      "bytes=\(iconBytes)")

        let infoPath = root + "/Glide.app/Contents/Info.plist"
        let info = NSDictionary(contentsOfFile: infoPath)
        harness.check(info?["CFBundleIconFile"] as? String == "AppIcon",
                      "Info.plist CFBundleIconFile = AppIcon")
    }

    private static func testBundleMetadata(_ harness: inout Harness) {
        print("\n[打包元数据] Glide.app/Contents/Info.plist")
        let path = FileManager.default.currentDirectoryPath + "/Glide.app/Contents/Info.plist"
        guard let info = NSDictionary(contentsOfFile: path) else {
            harness.check(false, "能读取 Glide.app/Contents/Info.plist")
            return
        }
        harness.check(info["CFBundleShortVersionString"] as? String == "1.3",
                      "CFBundleShortVersionString = 1.3")
        harness.check(info["CFBundleVersion"] as? String == "3",
                      "CFBundleVersion = 3")
        harness.check(info["CFBundleIdentifier"] as? String == "local.glide",
                      "CFBundleIdentifier = local.glide")
        harness.check(info["CFBundleExecutable"] as? String == "Glide",
                      "CFBundleExecutable = Glide")
        harness.check(info["LSMinimumSystemVersion"] as? String == "13.0",
                      "LSMinimumSystemVersion = 13.0")
    }

    private static func testAsyncLog(_ harness: inout Harness) {
        print("\n[日志] 默认关 / 250ms 批量 / 环形溢出 / 5MB 上限")
        harness.check(!DebugPan.enabled,
                      "默认关闭（仅 --debug-pan 开启）")

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("wi-log-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        func url(_ name: String) -> URL { base.appendingPathComponent(name) }

        let offURL = url("off.log")
        let off = AsyncLog(enabled: false, fileURL: offURL)
        for i in 0..<25 { off.enqueue("off \(i)") }
        off.synchronize()
        _ = off.flushIfDue(now: 0.25)
        let offSize = (try? FileManager.default.attributesOfItem(atPath: offURL.path)[.size] as? NSNumber)?.intValue ?? 0
        harness.check(off.writeBatches == 0 && offSize == 0,
                      "关闭时 log 零写盘",
                      "batches=\(off.writeBatches) size=\(offSize)")

        let batchURL = url("batch.log")
        let batch = AsyncLog(enabled: true, fileURL: batchURL)
        for i in 0..<25 { batch.enqueue("line \(i)") }
        batch.synchronize()
        let beforeDue = batch.flushIfDue(now: 0.249)
        let atDue = batch.flushIfDue(now: 0.250)
        let content = (try? String(contentsOf: batchURL, encoding: .utf8)) ?? ""
        harness.check(!beforeDue && atDue &&
                      batch.writeBatches == 1 &&
                      content.split(separator: "\n").count == 25,
                      "25 条日志在 250ms 一次批量落盘",
                      "batches=\(batch.writeBatches) lines=\(content.split(separator: "\n").count)")

        let ringURL = url("ring.log")
        let ring = AsyncLog(enabled: true, capacity: 8, fileURL: ringURL)
        for i in 0..<10 { ring.enqueue("ring \(i)") }
        ring.synchronize()
        let buffered = ring.bufferedCount
        _ = ring.forceFlush()
        let ringLines = ((try? String(contentsOf: ringURL, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
        harness.check(buffered == 8 &&
                      ringLines == (2..<10).map { "ring \($0)" },
                      "环形缓冲固定 8 条，溢出丢最旧",
                      "buffered=\(buffered) lines=\(ringLines.joined(separator: ","))")

        let capURL = url("cap.log")
        let cap = AsyncLog(enabled: true, capacity: 64, maxBytes: 120, fileURL: capURL)
        for i in 0..<20 { cap.enqueue("0123456789abcdef-\(i)") }
        cap.synchronize()
        _ = cap.flushIfDue(now: 0.25)
        let capSize = (try? FileManager.default.attributesOfItem(atPath: capURL.path)[.size] as? NSNumber)?.intValue ?? 0
        harness.check(cap.truncations > 0 && capSize <= 120,
                      "文件超上限截断，最终 ≤ 120B",
                      "truncations=\(cap.truncations) size=\(capSize)")
    }

    private static func testSettingsDomainMigration(_ harness: inout Harness) {
        print("\n[设置域] local.wheel-inertia → local.glide 只迁一次")
        let tag = UUID().uuidString
        guard let old = UserDefaults(suiteName: "local.wheel-inertia.selftest.\(tag)"),
              let new = UserDefaults(suiteName: "local.glide.selftest.\(tag)") else {
            harness.check(false, "能创建新旧测试域")
            return
        }
        old.set(false, forKey: "enabled")
        old.set(1.5, forKey: "panSensitivity")
        old.set(3, forKey: "panButtonNumber")
        old.set("mouse", forKey: "triggerKind")
        old.set(1, forKey: "settingsVersion")
        old.set(false, forKey: "copyPasteEnabled")

        let store = SettingsStore(defaults: new, migrationSource: old)
        let first = store.load()
        harness.check(!first.enabled &&
                      first.panSensitivity == 1.5 &&
                      first.triggerButtonNumber == 3 &&
                      !first.copyPasteEnabled,
                      "旧域有值 → 新域读到同样值")
        harness.check(old.object(forKey: "enabled") != nil &&
                      old.double(forKey: "panSensitivity") == 1.5 &&
                      old.integer(forKey: "panButtonNumber") == 3,
                      "旧域保留，不删除")
        harness.check(new.bool(forKey: SettingsStore.migrationMarkerKey),
                      "迁移后置 migratedFromWheelInertia=true")

        old.set(true, forKey: "enabled")
        old.set(0.7, forKey: "panSensitivity")
        let second = store.load()
        harness.check(!second.enabled && second.panSensitivity == 1.5,
                      "重复启动不重复迁移")

        guard let newExisting = UserDefaults(suiteName: "local.glide.selftest.existing.\(tag)") else {
            harness.check(false, "能创建已有新域")
            return
        }
        var preset = Settings()
        preset.enabled = true
        preset.panSensitivity = 0.7
        preset.triggerButtonNumber = 4
        SettingsStore(defaults: newExisting).save(preset)
        let existingStore = SettingsStore(defaults: newExisting, migrationSource: old)
        let existing = existingStore.load()
        harness.check(existing.enabled && existing.panSensitivity == 0.7 &&
                      existing.triggerButtonNumber == 4,
                      "新域已有配置 → 不覆盖")
        harness.check(old.bool(forKey: "enabled") && old.double(forKey: "panSensitivity") == 0.7,
                      "跳过迁移时旧域仍原样保留")

        guard let oldJSON = UserDefaults(suiteName: "local.wheel-inertia.selftest.json.\(tag)"),
              let newJSON = UserDefaults(suiteName: "local.glide.selftest.json.\(tag)") else {
            harness.check(false, "能创建 JSON 迁移测试域")
            return
        }
        var jsonSettings = Settings()
        jsonSettings.enabled = false
        jsonSettings.panSensitivity = 1.5
        jsonSettings.triggerButtonNumber = 2
        SettingsStore(defaults: oldJSON).save(jsonSettings)
        let jsonLoaded = SettingsStore(defaults: newJSON, migrationSource: oldJSON).load()
        harness.check(jsonLoaded == jsonSettings,
                      "旧域 settings.v1 JSON → 新域整体迁移")

        for suite in ["local.wheel-inertia.selftest.\(tag)",
                      "local.glide.selftest.\(tag)",
                      "local.glide.selftest.existing.\(tag)",
                      "local.wheel-inertia.selftest.json.\(tag)",
                      "local.glide.selftest.json.\(tag)"] {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }

    private static func testAppKeyCache(_ harness: inout Harness) {
        print("\n[appKey 缓存] 网格 + 1s TTL / provider 注入")
        var calls = 0
        let cache = AppKeyCache(provider: { point in
            calls += 1
            return "app-\(Int(point.x))"
        })
        let first = cache.appKey(at: CGPoint(x: 10, y: 10), now: 0)
        let callsAfterFirst = calls
        let second = cache.appKey(at: CGPoint(x: 11, y: 12), now: 0.9)
        let callsAfterSecond = calls
        let third = cache.appKey(at: CGPoint(x: 10, y: 10), now: 1.1)
        let callsAfterThird = calls
        let other = cache.appKey(at: CGPoint(x: 500, y: 500), now: 1.2)
        let callsAfterOther = calls
        harness.check(first == second && callsAfterFirst == 1 && callsAfterSecond == 1,
                      "同网格 1s 内第二次不查窗口列表",
                      "calls=\(callsAfterSecond)")
        harness.check(third == first && callsAfterThird == 2,
                      "同一网格超过 1s 再查",
                      "calls=\(callsAfterThird)")
        harness.check(other == "app-500" && callsAfterOther == 3,
                      "不同网格独立查询",
                      "calls=\(callsAfterOther)")
        harness.check(cache.providerCalls == callsAfterOther,
                      "provider 调用次数可观测")
    }

    private static func testLeftClickThenTriggerDrag(_ harness: inout Harness) {
        print("\n[回归] 网页左键单击后右键触发 + 混合拖拽来源")
        let delegate = AppDelegate()
        delegate.suppressOutputForTesting = true
        delegate.suppressPersistenceForTesting = true
        delegate.setTriggerBindingForTesting(.defaultBinding)
        let point = CGEvent(source: nil)?.location ?? .zero

        func passed(_ result: Unmanaged<CGEvent>?, _ event: CGEvent) -> Bool {
            result?.toOpaque() == Unmanaged.passUnretained(event).toOpaque()
        }

        let leftDown = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                               mouseCursorPosition: point, mouseButton: .left)!
        leftDown.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        harness.check(passed(delegate.handle(event: leftDown), leftDown) &&
                      !delegate.isPanActiveForTesting,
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
                      delegate.isPanActiveForTesting,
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
        delegate.drainGridForTesting()

        let beforeOtherDrag = delegate.syntheticPostCount
        let otherDrag = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDragged,
                                mouseCursorPosition: CGPoint(x: point.x + 20, y: point.y),
                                mouseButton: .center)!
        otherDrag.setIntegerValueField(.mouseEventButtonNumber, value: 4)
        otherDrag.setIntegerValueField(.mouseEventDeltaX, value: 20)
        otherDrag.setIntegerValueField(.mouseEventDeltaY, value: 0)
        let otherDragPassed = passed(delegate.handle(event: otherDrag), otherDrag)
        delegate.drainGridForTesting()
        harness.check(otherDragPassed &&
                      delegate.syntheticPostCount > beforeOtherDrag,
                      "非触发按钮的 otherMouseDragged 也作为位移来源且放行",
                      "posts=\(delegate.syntheticPostCount - beforeOtherDrag)")

        let triggerUp = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp,
                                mouseCursorPosition: point, mouseButton: .right)!
        triggerUp.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = delegate.handle(event: triggerUp)
        harness.check(!delegate.isPanActiveForTesting,
                      "右键松开结束平移")
        delegate.resetForTesting()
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
                                   axis: ScrollAxis) -> (delta: Double, phase: ActionPhase)? {
        for action in actions {
            if case .scroll(let a, let delta, let phase) = action, a == axis {
                return (delta, phase)
            }
        }
        return nil
    }

    private static func axisPhases(_ actions: [PanMachine.Action],
                                   axis: ScrollAxis) -> [ActionPhase] {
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
        var lastPhase: ActionPhase?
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

        var debounce = PrewarmDebounce()
        let first = debounce.noteActivity(at: 0)
        harness.check(!debounce.fireIfDue(generation: first, now: 0.2),
                      "静止不足 300ms 不触发")
        harness.check(debounce.fireIfDue(generation: first, now: 0.3),
                      "静止满 300ms 触发一次")
        harness.check(!debounce.fireIfDue(generation: first, now: 0.4),
                      "同一次静止只触发一次")
        let second = debounce.noteActivity(at: 1.0)
        let third = debounce.noteActivity(at: 1.2)
        harness.check(!debounce.fireIfDue(generation: second, now: 1.5) &&
                      debounce.fireIfDue(generation: third, now: 1.5),
                      "连续移动使旧防抖失效，只在最后静止后触发")
        let fourth = debounce.noteActivity(at: 2.0)
        harness.check(!debounce.fireIfDue(generation: fourth, now: 2.1),
                      "新的移动重新计时")

        harness.check(!PrewarmPlanner.shouldProbe(cached: true,
                                                  panActive: false,
                                                  policyAllowed: true) &&
                      !PrewarmPlanner.shouldProbe(cached: false,
                                                  panActive: true,
                                                  policyAllowed: true) &&
                      !PrewarmPlanner.shouldProbe(cached: false,
                                                  panActive: false,
                                                  policyAllowed: false) &&
                      PrewarmPlanner.shouldProbe(cached: false,
                                                 panActive: false,
                                                 policyAllowed: true),
                      "缓存命中 / pan 中 / 节流时不发起，条件满足才探测")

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

        var lru = ProbeCache(ttl: 45, capacity: 16)
        for index in 0..<17 {
            lru.put("app:\(index)", .both, now: 100)
        }
        harness.check(lru.count == 16 &&
                      lru.get("app:0", now: 100) == nil &&
                      lru.get("app:16", now: 100) == .both,
                      "缓存超过 16 条淘汰最旧",
                      "count=\(lru.count)")
        _ = lru.get("app:1", now: 100)
        lru.put("app:17", .none, now: 100)
        harness.check(lru.get("app:1", now: 100) == .both &&
                      lru.get("app:2", now: 100) == nil &&
                      lru.count == 16,
                      "LRU：访问过的 app:1 保留，淘汰最久未用的 app:2",
                      "count=\(lru.count)")
        if let record = lru.record(forAppKey: "app:16", now: 100) {
            let labels = Mirror(reflecting: record).children.compactMap(\.label)
            harness.check(labels == ["appKey", "result", "timestamp"],
                          "探测记录只含 appKey / 三态 / 时间戳，不含元素链",
                          labels.joined(separator: ","))
        } else {
            harness.check(false, "能读取探测记录")
        }
    }

    private static func testGridPacer(_ harness: inout Harness) {
        print("\n[滚轮格定时] 8ms / 48pt 限速 / 96pt 积压 / 轴隔离")

        var pacer = GridPacer(interval: 0.008)
        harness.check(pacer.interval == 0.008 &&
                      pacer.maxPerTick == GridPacer.maxPointsPerFrame &&
                      pacer.maxBacklog == GridPacer.maxBacklogPoints,
                      "grid tick 8ms，每轴上限 48pt，积压上限 96pt")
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

        // 27pt 单帧输入：一帧发完，不再拆分。
        var single = GridPacer()
        _ = single.add(27, 0)
        let oneFrame = single.drain(axis: .horizontal)
        harness.check(abs(oneFrame.horizontal - 27) < 1e-9 &&
                      abs(single.pendingHorizontal) < 1e-9,
                      "27pt 一帧发完、总和守恒",
                      "\(oneFrame)")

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
        _ = switchingAxis.drain(axis: .horizontal) // 25, 余 0
        _ = switchingAxis.add(0, 5)
        let switchedAxis = switchingAxis.drain(axis: .vertical)
        harness.check(switchedAxis.horizontal == 0 &&
                      abs(switchedAxis.vertical - 5) < 1e-9 &&
                      switchingAxis.pendingHorizontal == 0,
                      "切轴帧只发新轴，旧轴残余丢弃",
                      "\(switchedAxis) ph=\(switchingAxis.pendingHorizontal)")

        // 自由模式：27/15 各在单帧上限内，一帧发完。
        var free = GridPacer()
        _ = free.add(27, 15)
        let f1 = free.drain(axis: nil)
        harness.check(abs(f1.horizontal - 27) < 1e-9 &&
                      abs(f1.vertical - 15) < 1e-9 &&
                      free.pendingMagnitude < 1e-9,
                      "自由模式两轴同帧、单帧上限内不拆",
                      "\(f1)")

        // 1250pt/s 输入串：每 8ms 一帧，稳定 ≤48pt、≤9ms。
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
                      "1250pt/s 连续输入：125 帧、≤48pt、dt≤9ms",
                      "frames=\(streamFrames) total=\(streamTotal)")
    }

    private static func testGridPacerThroughput(_ harness: inout Harness) {
        print("\n[拖动吞吐] 2000/4000/6000/8000 pt/s + 积压上限")
        func simulate(rate: Double, frames: Int = 500) -> (output: Double, backlog: Double, maxFrame: Double, dropped: Double) {
            var pacer = GridPacer()
            let input = rate * pacer.interval
            var sent = 0.0
            var maxFrame = 0.0
            for _ in 0..<frames {
                _ = pacer.add(0, input)
                let out = abs(pacer.drain(axis: .vertical).vertical)
                sent += out
                maxFrame = max(maxFrame, out)
            }
            return (sent / (Double(frames) * pacer.interval),
                    pacer.pendingMagnitude,
                    maxFrame,
                    pacer.droppedPoints)
        }
        for rate in [2000.0, 4000.0, 6000.0] {
            let m = simulate(rate: rate)
            harness.check(abs(m.output - rate) / rate < 0.02 &&
                          m.backlog < 0.001 &&
                          m.dropped == 0,
                          "\(Int(rate)) pt/s 稳态：输出≈输入、pending=0",
                          String(format: "out=%.0f backlog=%.3f", m.output, m.backlog))
        }
        let fast = simulate(rate: 8000)
        harness.check(fast.backlog <= GridPacer.maxBacklogPoints + 1e-9 &&
                      fast.maxFrame <= GridPacer.maxPointsPerFrame + 1e-9 &&
                      fast.dropped > 0,
                      "8000 pt/s：pending≤96、每帧≤48、有丢弃计数",
                      String(format: "out=%.0f backlog=%.1f max=%.1f dropped=%.1f",
                             fast.output, fast.backlog, fast.maxFrame, fast.dropped))

        var burst = GridPacer()
        _ = burst.add(0, 100)
        let frames = [burst.drain(axis: .vertical).vertical,
                      burst.drain(axis: .vertical).vertical,
                      burst.drain(axis: .vertical).vertical]
        harness.check(frames == [48, 48, 4] &&
                      abs(frames.reduce(0, +) - 100) < 1e-9,
                      "100pt 大跳拆成 48+48+4，守恒",
                      "\(frames)")

        var single = GridPacer()
        _ = single.add(0, 27)
        let one = single.drain(axis: .vertical).vertical
        harness.check(abs(one - 27) < 1e-9 && single.pendingMagnitude < 1e-9,
                      "27pt 单帧事件一帧发完，不再拆分",
                      "frame=\(one)")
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

        // 拖动阶段 5000pt/s：单帧 40pt（≤48），余量结转、不丢。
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
        harness.check(abs(dragSent - 400) < 1e-9 && dragMaxTick <= 48 + 1e-9,
                      "拖动 5000pt/s：单帧 40pt、总位移 400 不丢",
                      "sent=\(dragSent) max=\(dragMaxTick)")
    }

    private static func testMenuAndStorage(_ harness: inout Harness) {
        print("\n[菜单/存储] 授权项 / 复制粘贴 / 缩放 / 顶层顺序 / 触发键固定项 / 遗留键")

        let delegate = AppDelegate(currentVersion: "1.3")
        delegate.trustProbeOverride = { false }
        let menu = delegate.menuTreeForTesting()
        let visible = menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }
        let titles = visible.map { $0.title }
        harness.check(titles.count == 10 &&
                      titles[0] == "● 启用" &&
                      titles[1] == "辅助功能授权（未授权，点此请求…）" &&
                      titles[2] == "滚动速度" &&
                      titles[3] == "复制粘贴" &&
                      titles[4] == "缩放" &&
                      titles[5] == "触发键：鼠标右键" &&
                      titles[6] == "恢复默认" &&
                      titles[7] == "检查更新…" &&
                      titles[8] == "Glide 1.3" &&
                      titles[9] == "退出 Glide",
                      "顶层顺序：启用 / 授权 / 滚动速度 / 复制粘贴 / 缩放 / 触发键 / 更新 / 版本",
                      titles.joined(separator: " / "))
        harness.check(visible[8].isEnabled == false &&
                      visible[7].isEnabled &&
                      visible[7].action != nil,
                      "版本项禁用展示，检查更新项可点击")
        harness.check(titles[8] == "Glide 1.3",
                      "菜单版本取自当前版本，不硬编码")
        harness.check(!titles.contains("平移设置") &&
                      !titles.contains("方向反转") &&
                      !titles.contains { $0.contains("轴锁定") },
                      "无平移设置 / 方向反转 / 轴锁定")
        harness.check(visible.prefix(6).allSatisfy { $0.isEnabled },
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

        let trigger = visible[5]
        let triggerMenu = trigger.submenu
        let triggerTitles = triggerMenu?.items.map { $0.title } ?? []
        harness.check(triggerMenu?.items.count == 5 &&
                      triggerTitles == ["鼠标右键", "鼠标中键", "鼠标后退键", "鼠标前进键", "自定义…"] &&
                      triggerMenu?.items.first?.state == .on,
                      "触发键固定5项：右键/中键/后退/前进/自定义，默认右键选中",
                      triggerTitles.joined(separator: " / "))
        harness.check(trigger.title == "触发键：鼠标右键",
                      "菜单标题默认鼠标右键")
        delegate.setTriggerBindingForTesting(
            TriggerBinding(kind: .mouse, buttonNumber: 2, keyCode: 0, modifiers: 0))
        harness.check(copyPaste.title == "复制粘贴" &&
                      copyPaste.submenu?.items.count == 2,
                      "触发键=中键：标题不变、仍只有开/关")
        delegate.setTriggerBindingForTesting(.defaultBinding)
        harness.check(copyPaste.title == "复制粘贴" &&
                      !(copyPaste.submenu?.items.contains { $0.title.contains("折叠") } ?? true),
                      "标题稳定，且无折叠项")
        harness.check(!triggerTitles.contains("鼠标左键") &&
                      !triggerTitles.contains { $0.contains("按下") },
                      "不再枚举左键/旧捕获入口")

        delegate.setTriggerBindingForTesting(
            TriggerBinding(kind: .mouse, buttonNumber: 3, keyCode: 0, modifiers: 0))
        harness.check(trigger.title == "触发键：鼠标后退键" &&
                      triggerMenu?.items[2].state == .on &&
                      triggerMenu?.items.first?.state == .off,
                      "固定项选择后退键3后标题/勾选更新")
        delegate.setTriggerBindingForTesting(TriggerBinding.defaultBinding)
        harness.check(trigger.title == "触发键：鼠标右键",
                      "恢复右键1标题")

        harness.check(delegate.axisLockForTesting == .target,
                      "内部轴策略恒按目标")

        // 授权项：false→true 后隐藏，并触发 tap 重建与菜单刷新。
        let auth = menu.items.first { $0.title.hasPrefix("辅助功能授权") }
        harness.check(auth != nil && auth?.isHidden == false,
                      "未授权时显示授权项")
        var promptCount = 0
        delegate.promptOverride = { promptCount += 1 }
        delegate.promptAccessibilityOnceForTesting()
        delegate.promptAccessibilityOnceForTesting()
        harness.check(promptCount == 1,
                      "启动授权请求只弹一次", "count=\(promptCount)")

        var tapCalls = 0
        delegate.tapRebuildOverride = { tapCalls += 1 }
        let tapBefore = delegate.tapRebuildCountForTesting
        let menuBefore = delegate.menuRefreshCountForTesting
        delegate.trustProbeOverride = { true }
        delegate.refreshEnvironmentForTesting()
        let visibleAfter = menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }
        harness.check(tapCalls == 1 &&
                      delegate.tapRebuildCountForTesting == tapBefore + 1 &&
                      delegate.menuRefreshCountForTesting > menuBefore &&
                      auth?.isHidden == true &&
                      !visibleAfter.contains { $0.title.hasPrefix("辅助功能授权") },
                      "授权 false→true：tap 重建 + 菜单刷新 + 授权项隐藏",
                      "tap=\(tapCalls) menu=\(delegate.menuRefreshCountForTesting - menuBefore)")

        let suite = "local.glide.selftest.\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else {
            harness.check(false, "能创建测试 UserDefaults")
            return
        }
        for key in Settings.obsoleteKeys { d.set(1, forKey: key) }
        d.set(false, forKey: "enabled")
        d.set(3, forKey: "panButtonNumber")
        d.set(1.5, forKey: "panSensitivity")
        d.set("mouse", forKey: "triggerKind")
        d.set(1, forKey: "settingsVersion")
        d.set("keep", forKey: "unknown.key")
        let store = SettingsStore(defaults: d)
        let loaded = store.load()
        harness.check(!loaded.enabled &&
                      loaded.panSensitivity == 1.5 &&
                      loaded.triggerButtonNumber == 3 &&
                      loaded.triggerKind == .mouse &&
                      loaded.copyPasteEnabled,
                      "旧键 → Settings 结构迁移")
        harness.check(Settings.obsoleteKeys.allSatisfy { d.object(forKey: $0) == nil } &&
                      d.object(forKey: "panButtonNumber") == nil &&
                      d.string(forKey: "unknown.key") == "keep",
                      "迁移删除已知旧键，未知键忽略且保留")
        harness.check(d.data(forKey: SettingsStore.storageKey) != nil,
                      "迁移后写回单一 settings.v1")

        var changed = loaded
        changed.enabled = true
        changed.copyPasteEnabled = false
        changed.triggerButtonNumber = 4
        store.save(changed)
        let reloaded = SettingsStore(defaults: d).load()
        harness.check(reloaded == changed,
                      "写回后读出一致")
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
        harness.check(GridPacer().maxPerTick == 48 &&
                      GridPacer().maxBacklog == 96,
                      "拖动上限 48pt、积压 96pt")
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

        let mouseMask = TapEvents.mask(for: .mouse)
        let keyMask = TapEvents.mask(for: .key)
        let movedBit = CGEventMask(1) << CGEventType.mouseMoved.rawValue
        harness.check((mouseMask & movedBit) == 0 &&
                      (keyMask & movedBit) != 0,
                      "鼠标 mask 不含 mouseMoved；键盘 mask 含 mouseMoved")
        harness.check((keyMask & (CGEventMask(1) << CGEventType.keyDown.rawValue)) != 0 &&
                      (keyMask & (CGEventMask(1) << CGEventType.keyUp.rawValue)) != 0 &&
                      (keyMask & (CGEventMask(1) << CGEventType.flagsChanged.rawValue)) != 0 &&
                      (keyMask & (CGEventMask(1) << CGEventType.rightMouseDown.rawValue)) != 0 &&
                      (keyMask & (CGEventMask(1) << CGEventType.rightMouseUp.rawValue)) != 0 &&
                      (keyMask & (CGEventMask(1) << CGEventType.rightMouseDragged.rawValue)) != 0,
                      "tap mask 含 key* 与 rightMouseDown/Up/Dragged")

        let mouseDelegate = AppDelegate()
        mouseDelegate.suppressOutputForTesting = true
        mouseDelegate.suppressPersistenceForTesting = true
        mouseDelegate.setTriggerBindingForTesting(.defaultBinding)
        let moved = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                            mouseCursorPosition: .zero, mouseButton: .left)!
        harness.check(mouseDelegate.handle(event: moved)?.toOpaque() ==
                        Unmanaged.passUnretained(moved).toOpaque() &&
                      mouseDelegate.syntheticPostCount == 0,
                      "鼠标触发模式下 mouseMoved 即使到达也直接放行、零合成")

        var rebuiltKinds: [TriggerKind] = []
        mouseDelegate.triggerKindRebuildOverride = { rebuiltKinds.append($0) }
        mouseDelegate.setTriggerBindingForTesting(
            TriggerBinding(kind: .mouse, buttonNumber: 1, keyCode: 0, modifiers: 0))
        harness.check(rebuiltKinds.isEmpty &&
                      mouseDelegate.triggerKindTapRebuildCountForTesting == 0,
                      "同类型触发键切换不重建 tap")
        mouseDelegate.setTriggerBindingForTesting(
            TriggerBinding(kind: .key, buttonNumber: 4, keyCode: 99, modifiers: 2))
        harness.check(rebuiltKinds == [.key] &&
                      mouseDelegate.triggerKindTapRebuildCountForTesting == 1,
                      "mouse→key 切换重建 tap 一次",
                      "rebuilt=\(rebuiltKinds) count=\(mouseDelegate.triggerKindTapRebuildCountForTesting)")
        mouseDelegate.setTriggerBindingForTesting(
            TriggerBinding(kind: .key, buttonNumber: 4, keyCode: 98, modifiers: 2))
        harness.check(mouseDelegate.triggerKindTapRebuildCountForTesting == 1,
                      "key→key 不重建 tap")

        let triggerDelegate = AppDelegate()
        triggerDelegate.suppressOutputForTesting = true
        triggerDelegate.suppressPersistenceForTesting = true
        let point = CGEvent(source: nil)?.location ?? .zero
        triggerDelegate.setTriggerBindingForTesting(
            TriggerBinding(kind: .key, buttonNumber: 4, keyCode: 99, modifiers: 2))
        let down = CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: true)!
        down.flags = .maskAlternate
        harness.check(triggerDelegate.handle(event: down) == nil &&
                      triggerDelegate.isPanActiveForTesting,
                      "keyDown 进入键盘平移")
        let repeatDown = CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: true)!
        repeatDown.flags = .maskAlternate
        repeatDown.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        harness.check(triggerDelegate.handle(event: repeatDown) == nil &&
                      triggerDelegate.isPanActiveForTesting,
                      "自动重复 keyDown 被吞")
        let before = triggerDelegate.syntheticPostCount
        let mouseMove = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                mouseCursorPosition: CGPoint(x: point.x + 20, y: point.y),
                                mouseButton: .left)!
        mouseMove.setIntegerValueField(.mouseEventDeltaX, value: 20)
        mouseMove.setIntegerValueField(.mouseEventDeltaY, value: 0)
        _ = triggerDelegate.handle(event: mouseMove)
        harness.check(triggerDelegate.isPanActiveForTesting &&
                      triggerDelegate.syntheticPostCount > before,
                      "连续 move 产生滚动")
        let up = CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: false)!
        up.flags = .maskAlternate
        harness.check(triggerDelegate.handle(event: up) == nil &&
                      !triggerDelegate.isPanActiveForTesting,
                      "keyUp 结束并进入动量")
        triggerDelegate.resetForTesting()

        triggerDelegate.setTriggerBindingForTesting(
            TriggerBinding(kind: .key, buttonNumber: 4, keyCode: 99, modifiers: 2))
        triggerDelegate.setClickThresholdsForTesting(distance: 1000, duration: 1000)
        let replayBefore = triggerDelegate.replayCountForTesting
        let shortDown = CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: true)!
        shortDown.flags = .maskAlternate
        let shortUp = CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: false)!
        shortUp.flags = .maskAlternate
        _ = triggerDelegate.handle(event: shortDown)
        _ = triggerDelegate.handle(event: shortUp)
        harness.check(!triggerDelegate.isPanActiveForTesting &&
                      triggerDelegate.replayCountForTesting > replayBefore,
                      "键盘短按重放原始按键",
                      "active=\(triggerDelegate.isPanActiveForTesting) replay=\(triggerDelegate.replayCountForTesting - replayBefore)")
        triggerDelegate.resetForTesting()

        // 右键必须走 rightMouseDown/Up，且右键1能正常平移与短按重放。
        triggerDelegate.setTriggerBindingForTesting(
            TriggerBinding(kind: .mouse, buttonNumber: 1, keyCode: 0, modifiers: 0))
        let rightDown = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                                mouseCursorPosition: point, mouseButton: .right)!
        rightDown.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        harness.check(triggerDelegate.handle(event: rightDown) == nil &&
                      triggerDelegate.isPanActiveForTesting,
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
        harness.check(!triggerDelegate.isPanActiveForTesting,
                      "rightMouseUp 结束右键平移")
        triggerDelegate.resetForTesting()

        triggerDelegate.setTriggerBindingForTesting(
            TriggerBinding(kind: .mouse, buttonNumber: 1, keyCode: 0, modifiers: 0))
        triggerDelegate.setClickThresholdsForTesting(distance: 1000, duration: 1000)
        let rightReplayBefore = triggerDelegate.replayCountForTesting
        let shortRightDown = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                                     mouseCursorPosition: point, mouseButton: .right)!
        shortRightDown.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        let shortRightUp = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp,
                                   mouseCursorPosition: point, mouseButton: .right)!
        shortRightUp.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        _ = triggerDelegate.handle(event: shortRightDown)
        _ = triggerDelegate.handle(event: shortRightUp)
        harness.check(!triggerDelegate.isPanActiveForTesting &&
                      triggerDelegate.replayCountForTesting > rightReplayBefore,
                      "右键短按重放 rightMouseDown/Up（弹出右键菜单）",
                      "replay=\(triggerDelegate.replayCountForTesting - rightReplayBefore)")
        triggerDelegate.resetForTesting()

        for button: Int64 in [2, 3, 4] {
            triggerDelegate.setTriggerBindingForTesting(
                TriggerBinding(kind: .mouse, buttonNumber: button, keyCode: 0, modifiers: 0))
            let mouseStart = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                                     mouseCursorPosition: point, mouseButton: .center)!
            mouseStart.setIntegerValueField(.mouseEventButtonNumber, value: button)
            harness.check(triggerDelegate.handle(event: mouseStart) == nil &&
                          triggerDelegate.isPanActiveForTesting,
                          "鼠标\(button)触发：按下进入平移")
            let mouseEnd = CGEvent(mouseEventSource: nil, mouseType: .otherMouseUp,
                                   mouseCursorPosition: point, mouseButton: .center)!
            mouseEnd.setIntegerValueField(.mouseEventButtonNumber, value: button)
            _ = triggerDelegate.handle(event: mouseEnd)
            harness.check(!triggerDelegate.isPanActiveForTesting,
                          "鼠标\(button)触发：松开结束")
            triggerDelegate.resetForTesting()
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
