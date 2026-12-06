import Foundation
import AppKit
import CoreGraphics

enum CopyOutcome: Equatable {
    case copied
    case emptySelection
}

enum CopyPasteConfig {
    static let copyMaxDuration: TimeInterval = 0.25
    static let copyMoveTolerance: CGFloat = 4
    static let copyKey: CGKeyCode = 8
    static let pasteKey: CGKeyCode = 9
    /// ⌘C 由目标 App 异步处理；分几次探测 pasteboard，避免误报失败。
    static let copyVerifyDelays: [TimeInterval] = [0.05, 0.10, 0.20]
}

enum LeftDownDecision: Equatable {
    case pass
    case swallowedForPaste
}

enum RightUpDecision: Equatable {
    case pass
    case swallow
    case copy(CopyOutcome, swallow: Bool)
}

/// 复制/粘贴组合键。所有判定集中在这里，AppDelegate 只负责把鼠标事件递进来。
final class CopyPaste {
    var isEnabled: () -> Bool = { true }
    var changeCount: () -> Int = { NSPasteboard.general.changeCount }
    var emitKey: (CGKeyCode) -> Void = { _ in }
    var onOutcome: (CopyOutcome) -> Void = { _ in }
    var schedule: (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private var leftDownAt: TimeInterval?
    private var rightDownAt: TimeInterval?
    private var rightDownSwallowed = false
    private var pathSinceRightDown: CGFloat = 0
    private var copyGeneration = 0

    func handleLeftDown(at timestamp: TimeInterval) -> LeftDownDecision {
        guard isEnabled() else { return .pass }
        if rightDownAt == nil {
            leftDownAt = timestamp
        }
        return .pass
    }

    func handleLeftUp() -> Bool {
        leftDownAt = nil
        return false
    }

    func handleRightDown(at timestamp: TimeInterval, swallowedByPan: Bool) {
        guard isEnabled() else { return }
        // 丢过 up 时先把上一次右键状态收掉，避免旧计时污染新组合键。
        rightDownAt = timestamp
        rightDownSwallowed = swallowedByPan
        pathSinceRightDown = 0
    }

    func handleRightUp(at timestamp: TimeInterval) -> RightUpDecision {
        guard let start = rightDownAt else { return .pass }
        let swallowed = rightDownSwallowed
        let isCopy = leftDownAt != nil &&
            timestamp - start < CopyPasteConfig.copyMaxDuration &&
            pathSinceRightDown < CopyPasteConfig.copyMoveTolerance
        rightDownAt = nil
        rightDownSwallowed = false
        pathSinceRightDown = 0
        if isCopy {
            return .copy(performCopy(), swallow: swallowed)
        }
        return .pass
    }

    /// 右键按住期间累计原始位移；复制阈值 4pt、粘贴阈值 3pt 共用这一份。
    func noteMovement(dx: Double, dy: Double) {
        guard rightDownAt != nil else { return }
        pathSinceRightDown += hypot(dx, dy)
    }

    func reset() {
        leftDownAt = nil
        rightDownAt = nil
        rightDownSwallowed = false
        pathSinceRightDown = 0
        copyGeneration += 1
    }

    func performCopy() -> CopyOutcome {
        let before = changeCount()
        emitKey(CopyPasteConfig.copyKey)
        if changeCount() != before {
            finish(.copied)
            return .copied
        }
        copyGeneration += 1
        let generation = copyGeneration
        scheduleCopyVerification(before: before, generation: generation, attempt: 0)
        return .emptySelection
    }

    private func scheduleCopyVerification(before: Int, generation: Int, attempt: Int) {
        let delays = CopyPasteConfig.copyVerifyDelays
        guard attempt < delays.count else {
            finish(.emptySelection)
            return
        }
        schedule(delays[attempt]) { [weak self] in
            guard let self, self.copyGeneration == generation else { return }
            if self.changeCount() != before {
                self.finish(.copied)
            } else {
                self.scheduleCopyVerification(before: before,
                                              generation: generation,
                                              attempt: attempt + 1)
            }
        }
    }

    private func finish(_ outcome: CopyOutcome) {
        onOutcome(outcome)
    }
}
