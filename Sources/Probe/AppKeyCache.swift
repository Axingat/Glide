import Foundation
import CoreGraphics
/// 光标位置网格 + 1s TTL 的 appKey 缓存；只给 probe/预热路径，不进手势关键路径。
final class AppKeyCache {
    private struct GridKey: Hashable {
        let x: Int
        let y: Int
    }
    private struct Entry {
        let value: String
        let time: TimeInterval
    }
    private let gridSize: CGFloat
    private let ttl: TimeInterval
    private let provider: (CGPoint) -> String
    private let lock = NSLock()
    private var entries: [GridKey: Entry] = [:]
    private(set) var providerCalls = 0

    init(gridSize: CGFloat = 64,
         ttl: TimeInterval = 1.0,
         provider: @escaping (CGPoint) -> String = { ScrollProbe.appKey(at: $0) }) {
        self.gridSize = max(1, gridSize)
        self.ttl = ttl
        self.provider = provider
    }

    func appKey(at point: CGPoint, now: TimeInterval) -> String {
        let key = GridKey(x: Int(floor(point.x / gridSize)),
                          y: Int(floor(point.y / gridSize)))
        lock.lock()
        if let entry = entries[key], now - entry.time < ttl {
            lock.unlock()
            return entry.value
        }
        lock.unlock()
        let value = provider(point)
        lock.lock()
        entries[key] = Entry(value: value, time: now)
        providerCalls += 1
        lock.unlock()
        return value
    }
}
