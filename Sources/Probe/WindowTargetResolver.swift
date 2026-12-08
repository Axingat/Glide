import Foundation
import CoreGraphics
import Darwin

/// 用 WindowServer 窗口列表捕获惯性目标并探活；不依赖辅助功能权限。
enum WindowTargetResolver {
    /// 取鼠标点下最前面的普通窗口（layer 0），默认排除自身进程。
    static func capture(at point: CGPoint,
                        excludingPID: pid_t = getpid()) -> InertiaTarget? {
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        for info in windows {
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 1
            guard layer == 0,
                  let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  owner != excludingPID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.contains(point) else { continue }
            return InertiaTarget(windowID: number,
                                 pid: pid_t(owner),
                                 frame: bounds,
                                 anchor: point)
        }
        return nil
    }

    /// 窗口仍存在且在屏（未关闭、未最小化、未隐藏、未切到其他空间）。
    /// 只查询单个 window ID，避免每帧拉全量窗口列表。
    static func isAlive(_ target: InertiaTarget) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionIncludingWindow],
            target.windowID
        ) as? [[String: Any]] else { return false }

        return windows.contains { info in
            let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
            let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            let onscreen = (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true
            return number == target.windowID
                && owner.map { pid_t($0) } == target.pid
                && onscreen
        }
    }
}
