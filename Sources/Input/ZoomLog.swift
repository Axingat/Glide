import Foundation

/// 缩放语义日志；只有 --debug-zoom 才写盘。
final class ZoomLog {
    let enabled: Bool
    private let async: AsyncLog

    init(enabled: Bool,
         fileURL: URL = URL(fileURLWithPath: "/tmp/glide-debug-zoom.log")) {
        self.enabled = enabled
        self.async = AsyncLog(enabled: enabled, fileURL: fileURL)
    }

    func log(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        async.enqueue(message())
    }

    func start() {
        guard enabled else { return }
        async.start()
    }

    func flushForTesting(now: TimeInterval) {
        async.synchronize()
        _ = async.flushIfDue(now: now)
    }
}

enum DebugZoom {
    static let shared = ZoomLog(enabled: CommandLine.arguments.contains("--debug-zoom"))
    static var enabled: Bool { shared.enabled }

    static func start() {
        guard enabled else { return }
        shared.start()
        log("=== Glide zoom log ===")
    }

    static func log(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        shared.log(message())
    }
}
