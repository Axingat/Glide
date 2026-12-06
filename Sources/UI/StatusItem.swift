import AppKit

enum FlashKind: Equatable {
    case success
    case failure
}

final class StatusItemController {
    let item: NSStatusItem
    private var baseImage: NSImage?
    private var baseTitle: String?
    private var flashTimer: Timer?

    init() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            if let image = NSImage(systemSymbolName: "computermouse.fill",
                                   accessibilityDescription: "Glide") {
                image.isTemplate = true
                button.image = image
                button.imagePosition = .imageOnly
                baseImage = image
            } else {
                button.title = "WI"
                baseTitle = "WI"
            }
            button.toolTip = "Glide"
        }
    }

    var toolTip: String? {
        get { item.button?.toolTip }
        set { item.button?.toolTip = newValue }
    }

    /// 菜单栏按钮临时换成成功/失败图标，duration 后恢复原图。
    func flash(_ kind: FlashKind, for duration: TimeInterval) {
        guard let button = item.button else { return }
        flashTimer?.invalidate()
        flashTimer = nil
        if let image = Self.flashImage(kind) {
            button.image = image
            button.title = ""
        } else {
            button.image = nil
            button.title = kind == .success ? "✓" : "!"
        }
        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.flashTimer = nil
            self.restoreBaseImage()
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        flashTimer = timer
    }

    private func restoreBaseImage() {
        guard let button = item.button else { return }
        if let baseImage {
            button.title = ""
            button.image = baseImage
        } else {
            button.image = nil
            button.title = baseTitle ?? "WI"
        }
    }

    private static func flashImage(_ kind: FlashKind) -> NSImage? {
        switch kind {
        case .success:
            guard let image = NSImage(systemSymbolName: "checkmark.circle.fill",
                                      accessibilityDescription: "复制成功") else {
                return nil
            }
            image.isTemplate = true
            return image
        case .failure:
            let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: NSRect(x: 6, y: 6, width: 6, height: 6)).fill()
                return true
            }
            image.isTemplate = false
            return image
        }
    }
}

/// 触觉反馈；测试可注入 performer。
enum Haptic {
    static var performer: (() -> Void)?

    static func tick() {
        if let performer {
            performer()
            return
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment,
                                                         performanceTime: .default)
    }
}
