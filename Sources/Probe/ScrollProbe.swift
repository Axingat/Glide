import Foundation
import CoreGraphics
import AppKit
import ApplicationServices
struct ProbeRecord: Equatable {
    let appKey: String
    let result: ScrollProbeResult
    let timestamp: TimeInterval
}

/// 只保留判定需要的 appKey / 三态结果 / 时间戳；容量 16，超出按 LRU 淘汰。
struct ProbeCache {
    static let defaultCapacity = 16
    var ttl: TimeInterval
    var capacity: Int
    private var entries: [String: ProbeRecord] = [:]
    private var recency: [String] = []

    init(ttl: TimeInterval = 45, capacity: Int = ProbeCache.defaultCapacity) {
        self.ttl = ttl
        self.capacity = max(1, capacity)
    }

    var count: Int { entries.count }

    mutating func put(_ key: String, _ result: ScrollProbeResult, now: TimeInterval) {
        pruneExpired(now: now)
        entries[key] = ProbeRecord(appKey: key, result: result, timestamp: now)
        touch(key)
        while entries.count > capacity, let oldest = recency.first {
            recency.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    mutating func get(_ key: String, now: TimeInterval) -> ScrollProbeResult? {
        record(forAppKey: key, now: now)?.result
    }

    mutating func record(forAppKey key: String, now: TimeInterval) -> ProbeRecord? {
        guard let entry = entries[key] else { return nil }
        guard now - entry.timestamp <= ttl else {
            entries.removeValue(forKey: key)
            recency.removeAll { $0 == key }
            return nil
        }
        touch(key)
        return entry
    }

    private mutating func touch(_ key: String) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }

    private mutating func pruneExpired(now: TimeInterval) {
        for (key, entry) in entries where now - entry.timestamp > ttl {
            entries.removeValue(forKey: key)
            recency.removeAll { $0 == key }
        }
    }
}

enum ProbeLaunchDecision: Equatable {
    case cached(ScrollProbeResult)
    case probe
}

/// 光标下目标的 AX 滚动能力探测。所有 AX 调用在后台队列，主线程只拿结果。
enum ScrollProbe {
    struct Report {
        let result: ScrollProbeResult
        let horizontal: Bool
        let vertical: Bool
        let chain: [String]
        let duration: TimeInterval
        let cacheHit: Bool
        let error: String?
    }

    private static let queue = DispatchQueue(label: "local.glide.ax-probe",
                                             qos: .userInitiated)
    private static let cacheLock = NSLock()
    private static var cache = ProbeCache(ttl: 45)
    private static let timeout: TimeInterval = 0.08

    /// 纯判定：AX 没有滚动条/range 但有滚动区域时是 rangeUnknown（Orca/Electron 常见）。
    static func classify(horizontal: Bool,
                         vertical: Bool,
                         sawScrollArea: Bool) -> ScrollProbeResult {
        if horizontal && vertical { return .both }
        if horizontal { return .horizontalOnly }
        if vertical { return .verticalOnly }
        return sawScrollArea ? .rangeUnknown : .none
    }

    static func chainEntry(role: String,
                           horizontal: Bool,
                           vertical: Bool,
                           rangeUnknown: Bool) -> String {
        let flags = "h=\(horizontal) v=\(vertical)"
            + (rangeUnknown ? " rangeUnknown=yes" : "")
        return "\(role) \(flags)"
    }

    static func flags(for result: ScrollProbeResult) -> (horizontal: Bool, vertical: Bool) {
        switch result {
        case .horizontalOnly: return (true, false)
        case .verticalOnly: return (false, true)
        case .both: return (true, true)
        case .none, .rangeUnknown: return (false, false)
        }
    }

    /// 按 App（pid + bundle id）缓存；用 WindowServer 找光标下窗口，不调用 AX。
    static func appKey(at point: CGPoint) -> String {
        if let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] {
            for info in windows {
                let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 1
                guard layer == 0,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      bounds.contains(point) else { continue }
                let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
                let bundle = NSRunningApplication(processIdentifier: pid_t(pid))?.bundleIdentifier
                    ?? "pid:\(pid)"
                return "\(pid):\(bundle)"
            }
        }
        if let front = NSWorkspace.shared.frontmostApplication {
            return "\(front.processIdentifier):\(front.bundleIdentifier ?? "unknown")"
        }
        return "unknown"
    }

    static func windowCenter(pid: pid_t) -> CGPoint? {
        if let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] {
            for info in windows {
                let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 1
                let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
                guard layer == 0, owner == pid,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                    continue
                }
                return CGPoint(x: bounds.midX, y: bounds.midY)
            }
        }
        return nil
    }

    static func cachedResult(forAppKey key: String,
                             now: TimeInterval = CACurrentMediaTime()) -> ScrollProbeResult? {
        cacheLock.lock()
        let result = cache.get(key, now: now)
        cacheLock.unlock()
        return result
    }

    static func cachedResult(at point: CGPoint,
                             now: TimeInterval = CACurrentMediaTime())
        -> (key: String, result: ScrollProbeResult)? {
        let key = appKey(at: point)
        guard let result = cachedResult(forAppKey: key, now: now) else { return nil }
        return (key, result)
    }

    static func launchDecision(cachedResult: ScrollProbeResult?) -> ProbeLaunchDecision {
        if let cachedResult { return .cached(cachedResult) }
        return .probe
    }

    /// 异步探测；60ms 后台预算 + 80ms 主线程兜底，绝不阻塞事件 tap。
    static func request(point: CGPoint,
                        collectChain: Bool = false,
                        completion: @escaping (ScrollProbeResult, Report) -> Void) {
        let started = CACurrentMediaTime()
        let box = CompletionBox(completion: completion)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            box.finish(.both, Report(result: .both,
                                     horizontal: false,
                                     vertical: false,
                                     chain: collectChain
                                        ? ["timeout after \(timeout)s"]
                                        : [],
                                     duration: CACurrentMediaTime() - started,
                                     cacheHit: false,
                                     error: "timeout"))
        }
        queue.async {
            let report = probeSync(point: point, collectChain: collectChain)
            box.finish(report.result, report)
        }
    }

    private final class CompletionBox {
        private let lock = NSLock()
        private var done = false
        private let completion: (ScrollProbeResult, Report) -> Void

        init(completion: @escaping (ScrollProbeResult, Report) -> Void) {
            self.completion = completion
        }

        func finish(_ result: ScrollProbeResult, _ report: Report) {
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            lock.unlock()
            DispatchQueue.main.async {
                self.completion(result, report)
            }
        }
    }

    static func probeSync(point: CGPoint, collectChain: Bool = false) -> Report {
        let started = CACurrentMediaTime()
        guard AXIsProcessTrusted() else {
            return Report(result: .both, horizontal: false, vertical: false,
                          chain: collectChain ? ["AXIsProcessTrusted=false"] : [],
                          duration: CACurrentMediaTime() - started,
                          cacheHit: false, error: "AX permission denied")
        }

        let system = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(system, 0.05)
        var element: AXUIElement?
        let error = AXUIElementCopyElementAtPosition(system,
                                                      Float(point.x),
                                                      Float(point.y),
                                                      &element)
        var start: AXUIElement? = element
        var fallback = ""
        if error != .success || start == nil {
            start = focusedWindowElement(system)
            fallback = "elementAtPosition error=\(error.rawValue); focusFallback"
        }
        guard let startElement = start else {
            return Report(result: .both, horizontal: false, vertical: false,
                          chain: collectChain ? [fallback, "no AX element"] : [],
                          duration: CACurrentMediaTime() - started,
                          cacheHit: false, error: "no AX element")
        }

        let key = appKey(at: point)
        let now = CACurrentMediaTime()
        if let cached = cachedResult(forAppKey: key, now: now) {
            let flags = self.flags(for: cached)
            return Report(result: cached,
                          horizontal: flags.horizontal,
                          vertical: flags.vertical,
                          chain: collectChain ? ["cache hit app=\(key)"] : [],
                          duration: CACurrentMediaTime() - started,
                          cacheHit: true, error: nil)
        }

        var horizontal = false
        var vertical = false
        var sawScrollArea = false
        var chain: [String] = []
        var limit = 240

        var current: AXUIElement? = startElement
        var depth = 0
        while let el = current, depth < 24, limit > 0 {
            _ = AXUIElementSetMessagingTimeout(el, 0.05)
            inspect(el, depth: 0, maxDepth: 2,
                    horizontal: &horizontal, vertical: &vertical,
                    sawScrollArea: &sawScrollArea,
                    chain: &chain, collectChain: collectChain, limit: &limit)
            current = axElement(copyAttribute(el, kAXParentAttribute as String))
            depth += 1
        }

        let result = classify(horizontal: horizontal,
                              vertical: vertical,
                              sawScrollArea: sawScrollArea)

        let report = Report(result: result, horizontal: horizontal,
                            vertical: vertical,
                            chain: collectChain
                                ? (fallback.isEmpty ? [] : [fallback]) + chain
                                : [],
                            duration: CACurrentMediaTime() - started,
                            cacheHit: false, error: nil)
        cacheLock.lock()
        cache.put(key, result, now: CACurrentMediaTime())
        cacheLock.unlock()
        return report
    }

    private static func focusedWindowElement(_ system: AXUIElement) -> AXUIElement? {
        guard let focusedApp = axElement(copyAttribute(system,
                                                       kAXFocusedApplicationAttribute as String))
        else { return nil }
        return axElement(copyAttribute(focusedApp, kAXFocusedWindowAttribute as String))
    }

    private static func inspect(_ element: AXUIElement,
                                depth: Int,
                                maxDepth: Int,
                                horizontal: inout Bool,
                                vertical: inout Bool,
                                sawScrollArea: inout Bool,
                                chain: inout [String],
                                collectChain: Bool,
                                limit: inout Int) {
        guard limit > 0 else { return }
        limit -= 1

        let role = stringAttribute(element, kAXRoleAttribute as String) ?? "?"
        let h = axElement(copyAttribute(element, kAXHorizontalScrollBarAttribute as String)) != nil
        let v = axElement(copyAttribute(element, kAXVerticalScrollBarAttribute as String)) != nil
        let orientation = stringAttribute(element, kAXOrientationAttribute as String)
        let hBar = role == "AXScrollBar" &&
            orientation == "AXHorizontalOrientation"
        let vBar = role == "AXScrollBar" &&
            orientation == "AXVerticalOrientation"
        let isScrollArea = role == "AXScrollArea" || role == "AXBrowser"
        if h || hBar { horizontal = true }
        if v || vBar { vertical = true }
        if isScrollArea { sawScrollArea = true }
        if collectChain,
           h || v || hBar || vBar || isScrollArea || depth == 0 {
            let rangeUnknown = isScrollArea && !h && !v
            let entry = chainEntry(role: role, horizontal: h || hBar,
                                   vertical: v || vBar,
                                   rangeUnknown: rangeUnknown)
            chain.append(String(repeating: "  ", count: depth) + entry)
        }

        guard depth < maxDepth else { return }
        for child in children(element).prefix(30) {
            inspect(child, depth: depth + 1, maxDepth: maxDepth,
                    horizontal: &horizontal, vertical: &vertical,
                    sawScrollArea: &sawScrollArea,
                    chain: &chain, collectChain: collectChain, limit: &limit)
            if limit <= 0 { break }
        }
    }

    private static func copyAttribute(_ element: AXUIElement,
                                      _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return error == .success ? value : nil
    }

    private static func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
        copyAttribute(element, name) as? String
    }

    private static func axElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        guard let value = copyAttribute(element, kAXChildrenAttribute as String) else {
            return []
        }
        if let array = value as? [AXUIElement] {
            return array
        }
        let array = value as? NSArray
        return (array ?? []).compactMap { axElement($0 as CFTypeRef) }
    }
}

/// --pan-harness：把 PanMachine 产生的真实水平事件投给 NSScrollView，
