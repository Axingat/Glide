import Foundation
import AppKit
import CoreGraphics

enum CopyOutcome: Equatable {
    case copied
    case skippedEmpty
    case emptySelection
}

enum CopyPasteConfig {
    static let copyMaxDuration: TimeInterval = 0.25
    static let copyMoveTolerance: CGFloat = 4
    static let pasteMoveTolerance: CGFloat = 3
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
    var onSuccess: () -> Void = { }
    var selectionProbe: () -> SelectionState = SelectionProbe.focusedSelection
    var schedule: (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private var leftDownAt: TimeInterval?
    private var rightDownAt: TimeInterval?
    private var rightDownSwallowed = false
    private var pathSinceRightDown: CGFloat = 0
    private var swallowLeftUntilUp = false
    private var rightPasted = false
    private var copyGeneration = 0

    var swallowsLeftEventsUntilUp: Bool { swallowLeftUntilUp }
    var swallowsRightEventsUntilUp: Bool {
        rightDownAt != nil && rightPasted && rightDownSwallowed
    }

    func handleLeftDown(at timestamp: TimeInterval) -> LeftDownDecision {
        guard isEnabled() else { return .pass }
        if swallowLeftUntilUp { return .swallowedForPaste }
        if rightDownAt != nil {
            // 右键按下后没有产生平移位移才判粘贴；否则左键完全交还原应用。
            guard pathSinceRightDown <= CopyPasteConfig.pasteMoveTolerance else {
                return .pass
            }
            swallowLeftUntilUp = true
            rightPasted = true
            emitKey(CopyPasteConfig.pasteKey)
            return .swallowedForPaste
        }
        if leftDownAt == nil {
            leftDownAt = timestamp
        }
        return .pass
    }

    func handleLeftUp() -> Bool {
        leftDownAt = nil
        if swallowLeftUntilUp {
            swallowLeftUntilUp = false
            return true
        }
        return false
    }

    func handleRightDown(at timestamp: TimeInterval, swallowedByPan: Bool) {
        guard isEnabled() else { return }
        // 丢过 up 时先把上一次右键状态收掉，避免旧计时污染新组合键。
        rightDownAt = timestamp
        rightDownSwallowed = swallowedByPan
        pathSinceRightDown = 0
        rightPasted = false
    }

    func handleRightUp(at timestamp: TimeInterval) -> RightUpDecision {
        guard let start = rightDownAt else { return .pass }
        let swallowed = rightDownSwallowed
        let pasted = rightPasted
        let isCopy = leftDownAt != nil &&
            timestamp - start < CopyPasteConfig.copyMaxDuration &&
            pathSinceRightDown < CopyPasteConfig.copyMoveTolerance
        rightDownAt = nil
        rightDownSwallowed = false
        pathSinceRightDown = 0
        rightPasted = false
        if isCopy {
            return .copy(performCopy(), swallow: swallowed)
        }
        return pasted && swallowed ? .swallow : .pass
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
        swallowLeftUntilUp = false
        rightPasted = false
        copyGeneration += 1
    }

    func performCopy() -> CopyOutcome {
        // 空/空白选区不进入复制流程：不发键、不触觉、不弹徽标。
        // AX 不可用或报错按 unknown 处理，继续走 changeCount 判定。
        if selectionProbe() == .empty {
            finish(.skippedEmpty)
            return .skippedEmpty
        }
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
        if outcome == .copied {
            onSuccess()
            Haptic.light()
        }
        onOutcome(outcome)
    }
}
