import Foundation
/// 250ms 批量写盘的异步日志；事件线程只 enqueue/append。
final class AsyncLog {
    let capacity: Int
    let flushInterval: TimeInterval
    let maxBytes: Int
    let fileURL: URL
    private let queue = DispatchQueue(label: "local.wheel-inertia.async-log")
    private var storage: [String?]
    private var writeIndex = 0
    private var count = 0
    private var lastFlush: TimeInterval = 0
    private var timer: DispatchSourceTimer?
    private(set) var enabled: Bool
    private(set) var writeBatches = 0
    private(set) var writtenLines = 0
    private(set) var truncations = 0

    init(enabled: Bool,
         capacity: Int = 4096,
         flushInterval: TimeInterval = 0.25,
         maxBytes: Int = 5 * 1024 * 1024,
         fileURL: URL = URL(fileURLWithPath: "/tmp/wheel-inertia-debug-pan.log")) {
        self.enabled = enabled
        self.capacity = max(1, capacity)
        self.flushInterval = flushInterval
        self.maxBytes = max(1, maxBytes)
        self.fileURL = fileURL
        self.storage = Array(repeating: nil, count: max(1, capacity))
    }

    func setEnabled(_ value: Bool) {
        queue.sync { enabled = value }
    }

    /// 事件线程完成格式化后只入队 append，磁盘写入由串行队列批量完成。
    func enqueue(_ line: String) {
        guard enabled else { return }
        queue.async { [weak self] in
            guard let self, self.enabled else { return }
            self.appendLocked(line)
        }
    }

    private func appendLocked(_ line: String) {
        storage[writeIndex] = line
        writeIndex = (writeIndex + 1) % capacity
        count = min(capacity, count + 1)
    }

    func synchronize() {
        queue.sync {}
    }

    var bufferedCount: Int {
        queue.sync { count }
    }

    @discardableResult
    func flushIfDue(now: TimeInterval) -> Bool {
        var didWrite = false
        queue.sync {
            guard now - lastFlush >= flushInterval else { return }
            lastFlush = now
            didWrite = flushLocked()
        }
        return didWrite
    }

    @discardableResult
    func forceFlush() -> Bool {
        var didWrite = false
        queue.sync { didWrite = flushLocked() }
        return didWrite
    }

    private func flushLocked() -> Bool {
        guard count > 0 else { return false }
        var lines: [String] = []
        lines.reserveCapacity(count)
        let start = (writeIndex - count + capacity) % capacity
        for i in 0..<count {
            if let line = storage[(start + i) % capacity] { lines.append(line) }
        }
        for i in 0..<storage.count { storage[i] = nil }
        writeIndex = 0
        count = 0
        guard !lines.isEmpty else { return false }
        let text = lines.joined(separator: "\n") + "\n"
        guard let data = text.data(using: .utf8) else { return false }

        let fm = FileManager.default
        let current = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.intValue ?? 0
        var payload = data
        if current + data.count > maxBytes {
            try? Data().write(to: fileURL, options: .atomic)
            truncations += 1
            if data.count > maxBytes {
                payload = data.suffix(maxBytes)
            }
        }
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return false }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: payload)
        } catch {
            return false
        }
        writeBatches += 1
        writtenLines += lines.count
        return true
    }

    func start() {
        guard enabled else { return }
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.flushInterval,
                           repeating: self.flushInterval,
                           leeway: .milliseconds(20))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.lastFlush = 0
                _ = self.flushLocked()
            }
            self.timer = timer
            timer.resume()
        }
    }
}
