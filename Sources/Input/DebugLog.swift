import Foundation
import CoreGraphics
import ApplicationServices
/// 默认关闭；只有 --debug-pan 才开启。关闭时先判开关，不构造日志字符串。
enum DebugPan {
    static let shared = AsyncLog(enabled: CommandLine.arguments.contains("--debug-pan"))
    static var enabled: Bool { shared.enabled }
    static let verbose = CommandLine.arguments.contains("--debug-pan")

    static func start() {
        guard enabled else { return }
        setbuf(stdout, nil)
        shared.start()
        log("=== Wheel Inertia pan log ===")
        log("pid=\(getpid()) ax=\(AXIsProcessTrusted()) post=\(CGPreflightPostEventAccess()) natural=\(SystemSettings.isNaturalScrolling())")
    }

    static func log(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        shared.enqueue(message())
    }
}
