import Foundation
import AppKit
// MARK: - 入口

if CommandLine.arguments.contains("--probe") {
    ProbeCLI.run()
}

if CommandLine.arguments.contains("--pan-harness") {
    exit(PanHarness.runCLI() ? 0 : 1)
}

if CommandLine.arguments.contains("--debug-buttons") {
    DebugButtons.run()
}

if CommandLine.arguments.contains("--self-test") {
    exit(SelfTest.run() ? 0 : 1)
}

if DebugPan.enabled {
    DebugPan.start()
}

exit(0)
