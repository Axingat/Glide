import Foundation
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
