import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore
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
