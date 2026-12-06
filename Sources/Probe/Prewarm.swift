import Foundation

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

/// 指针静止防抖：每次移动递增 generation，旧定时器失效；静止满 300ms 只放行一次。
struct PrewarmDebounce {
    static let interval: TimeInterval = 0.3
    private(set) var lastActivity: TimeInterval = -.infinity
    private(set) var generation = 0
    private var fired = false

    mutating func noteActivity(at timestamp: TimeInterval) -> Int {
        generation += 1
        lastActivity = timestamp
        fired = false
        return generation
    }

    mutating func fireIfDue(generation: Int, now: TimeInterval) -> Bool {
        guard generation == self.generation,
              !fired,
              now - lastActivity >= Self.interval else {
            return false
        }
        fired = true
        return true
    }
}

enum PrewarmPlanner {
    static func shouldProbe(cached: Bool,
                            panActive: Bool,
                            policyAllowed: Bool) -> Bool {
        !cached && !panActive && policyAllowed
    }
}
