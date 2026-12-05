import Foundation
// MARK: - 物理模型（无 GUI、无权限，可直接自检）

enum ScrollAxis: Equatable {
    case vertical
    case horizontal
}

/// PanMachine 内部动作序列；不映射、也不发送 CG 的 scroll/momentum phase。
enum ActionPhase: Equatable {
    case began
    case changed
    case ended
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

/// 应用全部可持久化配置。UserDefaults 只通过 SettingsStore 读写。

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

