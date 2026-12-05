import Foundation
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

/// 把累计位移按固定 tick 排空的纯模型；App 的 grid timer 使用同一逻辑。
/// 每轴每 tick 最多 maxPerTick；非自由模式只发锁定轴，次轴直接丢弃。
struct GridPacer {
    static let maxPointsPerFrame = 48.0
    static let maxBacklogPoints = 96.0

    let interval: TimeInterval
    let maxPerTick: Double
    let maxBacklog: Double
    private(set) var pendingHorizontal = 0.0
    private(set) var pendingVertical = 0.0
    private(set) var droppedPoints = 0.0
    private(set) var firstTickSent = false
    private(set) var lastAxis: ScrollAxis?

    init(interval: TimeInterval = 0.008,
         maxPerTick: Double = GridPacer.maxPointsPerFrame,
         maxBacklog: Double = GridPacer.maxBacklogPoints) {
        self.interval = interval
        self.maxPerTick = max(0.1, maxPerTick)
        self.maxBacklog = max(0, maxBacklog)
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
            trimBacklog()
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
            trimBacklog()
            return (h, 0)
        case .vertical:
            let v = clamped(pendingVertical)
            pendingVertical -= v
            pendingHorizontal = 0
            trimBacklog()
            return (0, v)
        }
    }

    private func clamped(_ value: Double) -> Double {
        min(max(value, -maxPerTick), maxPerTick)
    }

    /// 积压超过 2 帧（96pt）时按比例丢弃最旧积压，保证延迟有界。
    private mutating func trimBacklog() {
        let total = abs(pendingHorizontal) + abs(pendingVertical)
        guard total > maxBacklog, total > 0 else { return }
        let scale = maxBacklog / total
        pendingHorizontal *= scale
        pendingVertical *= scale
        droppedPoints += total - maxBacklog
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

