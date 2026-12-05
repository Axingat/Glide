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
