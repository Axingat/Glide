import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore
// MARK: - AX 探测 CLI

enum ProbeCLI {
    private static let logPath = "/tmp/wheel-inertia-probe.log"
    private static func emit(_ line: String) {
        print(line)
        if let data = (line + "\n").data(using: .utf8) {
            if let handle = FileHandle(forWritingAtPath: logPath) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            } else {
                try? (line + "\n").write(toFile: logPath, atomically: true, encoding: .utf8)
            }
        }
    }

    static func run() -> Never {
        setbuf(stdout, nil)
        try? "".write(toFile: logPath, atomically: true, encoding: .utf8)
        let point: CGPoint
        if let index = CommandLine.arguments.firstIndex(of: "--at"),
           index + 1 < CommandLine.arguments.count {
            let parts = CommandLine.arguments[index + 1].split(separator: ",")
            if parts.count == 2,
               let x = Double(parts[0]), let y = Double(parts[1]) {
                point = CGPoint(x: x, y: y)
            } else {
                emit("用法：--probe [--at x,y]")
                exit(2)
            }
        } else {
            point = CGEvent(source: nil)?.location ?? .zero
        }

        emit(String(format: "Wheel Inertia --probe at (%.1f, %.1f); AX=%d",
                    point.x, point.y, AXIsProcessTrusted() ? 1 : 0))
        guard AXIsProcessTrusted() else {
            _ = AXIsProcessTrustedWithOptions(
                [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            )
            emit("辅助功能未授权；授权后重试 --probe。")
            exit(2)
        }

        let report = ScrollProbe.probeSync(point: point)
        emit(String(format: "result=%@ horizontal=%@ vertical=%@ duration=%.1fms cache=%@ error=%@",
                    report.result.title,
                    report.horizontal ? "yes" : "no",
                    report.vertical ? "yes" : "no",
                    report.duration * 1000,
                    report.cacheHit ? "yes" : "no",
                    report.error ?? "-"))
        emit("chain:")
        for line in report.chain {
            emit("  \(line)")
        }
        exit(report.error == nil ? 0 : 1)
    }
}

// MARK: - 侧键探测

enum DebugButtons {
    static func run() -> Never {
        setbuf(stdout, nil)
        let trusted = AXIsProcessTrusted()
        let line = "Wheel Inertia --debug-buttons；辅助功能：\(trusted ? "已授权" : "未授权")"
        print(line)
        NSLog("[buttons] %@", line)

        guard trusted else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            print("请先在 系统设置 › 隐私与安全性 › 辅助功能 中授权，然后重新运行 --debug-buttons。")
            exit(2)
        }

        let mask =
            (CGEventMask(1) << CGEventType.otherMouseDown.rawValue) |
            (CGEventMask(1) << CGEventType.otherMouseUp.rawValue) |
            (CGEventMask(1) << CGEventType.otherMouseDragged.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: debugButtonsCallback,
            userInfo: nil
        ) else {
            print("事件 tap 创建失败；确认辅助功能权限后重试。")
            exit(3)
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        print("请按一下鼠标「后退」侧键；按下/拖动/松开都会打印。Ctrl-C 退出。")
        CFRunLoopRun()
        exit(0)
    }
}

private let debugButtonsCallback: CGEventTapCallBack = { _, type, event, _ in
    let name: String
    switch type {
    case .otherMouseDown: name = "down"
    case .otherMouseUp: name = "up"
    case .otherMouseDragged: name = "dragged"
    default: name = "type\(type.rawValue)"
    }
    let button = event.getIntegerValueField(.mouseEventButtonNumber)
    let location = event.location
    let clickState = event.getIntegerValueField(.mouseEventClickState)
    let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
    let sourceState = event.getIntegerValueField(.eventSourceStateID)
    let deviceID = Int64(NSEvent(cgEvent: event)?.deviceID ?? 0)
    let message = String(
        format: "otherMouse %@ buttonNumber=%lld location=(%.1f, %.1f) clickState=%lld sourcePID=%lld sourceState=%lld deviceID=%lld",
        name, button, location.x, location.y, clickState, sourcePID, sourceState, deviceID
    )
    print(message)
    NSLog("[buttons] %@", message)
    return Unmanaged.passUnretained(event)
}
