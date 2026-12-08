import AppKit
import QuartzCore

enum CursorBadgeConfig {
    static let level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    static let collectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .stationary, .fullScreenAuxiliary,
    ]
}

enum CursorBadgeTiming {
    static let fadeIn: TimeInterval = 0.06
    static let dwell: TimeInterval = 0.35
    static let fadeOut: TimeInterval = 0.20
}

enum CursorBadgeLayout {
    static let size = NSSize(width: 22, height: 22)
    static let cursorOffset = CGPoint(x: 14, y: 14)

    static func clampedFrame(cursor: CGPoint, visibleFrame: CGRect) -> CGRect {
        let proposed = CGPoint(x: cursor.x + cursorOffset.x,
                               y: cursor.y + cursorOffset.y)
        let x = max(visibleFrame.minX,
                    min(proposed.x, visibleFrame.maxX - size.width))
        let y = max(visibleFrame.minY,
                    min(proposed.y, visibleFrame.maxY - size.height))
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    static func visibleFrame(for cursor: CGPoint) -> CGRect {
        let screen = NSScreen.screens.first { $0.frame.contains(cursor) } ?? NSScreen.main
        return screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

protocol CursorBadgeSurface: AnyObject {
    var frame: NSRect { get }
    var alphaValue: CGFloat { get set }
    func setFrame(_ frame: NSRect)
    func orderFront()
    func orderOut()
    func animateAlpha(to value: CGFloat,
                      duration: TimeInterval,
                      completion: (() -> Void)?)
}

final class CursorBadgePanel: NSPanel, CursorBadgeSurface {
    private let effectView = NSVisualEffectView()
    private let imageView = NSImageView()

    init() {
        super.init(contentRect: NSRect(origin: .zero, size: CursorBadgeLayout.size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: false)
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        ignoresMouseEvents = true
        level = CursorBadgeConfig.level
        collectionBehavior = CursorBadgeConfig.collectionBehavior
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        hidesOnDeactivate = false

        effectView.frame = NSRect(origin: .zero, size: CursorBadgeLayout.size)
        effectView.autoresizingMask = [.width, .height]
        effectView.material = .hudWindow
        effectView.blendingMode = .withinWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 6
        effectView.layer?.masksToBounds = true
        contentView = effectView

        imageView.frame = NSRect(x: 5, y: 5, width: 12, height: 12)
        imageView.autoresizingMask = [.minXMargin, .maxXMargin,
                                      .minYMargin, .maxYMargin]
        imageView.imageScaling = .scaleProportionallyDown
        imageView.contentTintColor = .systemGreen
        prepareContent()
    }

    required init?(coder: NSCoder) {
        fatalError("CursorBadgePanel does not support NSCoder")
    }

    var hasContentForTesting: Bool {
        imageView.superview != nil || imageView.image != nil
    }

    func setFrame(_ frame: NSRect) {
        setFrame(frame, display: false)
    }

    func orderFront() {
        prepareContent()
        orderFront(nil)
    }

    func orderOut() {
        orderOut(nil)
        imageView.image = nil
        imageView.removeFromSuperview()
    }

    private func prepareContent() {
        imageView.image = NSImage(systemSymbolName: "checkmark",
                                  accessibilityDescription: "复制成功")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12,
                                                                 weight: .bold))
        if imageView.superview == nil {
            effectView.addSubview(imageView)
        }
    }

    func animateAlpha(to value: CGFloat,
                      duration: TimeInterval,
                      completion: (() -> Void)?) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = value
        }, completionHandler: {
            completion?()
        })
    }
}

/// 光标旁的单个成功徽标。重复触发只复用同一个 panel，并用 generation 丢弃旧计时。
final class CursorBadge {
    typealias SurfaceFactory = () -> CursorBadgeSurface
    typealias VisibleFrameProvider = (CGPoint) -> CGRect
    typealias Scheduler = (TimeInterval, @escaping () -> Void) -> Void

    private let makeSurface: SurfaceFactory
    private let visibleFrameProvider: VisibleFrameProvider
    private let scheduler: Scheduler
    private var surface: CursorBadgeSurface?
    private var generation = 0

    init(makeSurface: @escaping SurfaceFactory = { CursorBadgePanel() },
         visibleFrame: @escaping VisibleFrameProvider = { CursorBadgeLayout.visibleFrame(for: $0) },
         schedule: @escaping Scheduler = { delay, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
         }) {
        self.makeSurface = makeSurface
        self.visibleFrameProvider = visibleFrame
        self.scheduler = schedule
    }

    func show(at cursor: CGPoint = NSEvent.mouseLocation) {
        generation &+= 1
        let current = generation
        let surface = currentSurface()
        surface.setFrame(CursorBadgeLayout.clampedFrame(
            cursor: cursor,
            visibleFrame: visibleFrameProvider(cursor)))
        surface.alphaValue = 0
        surface.orderFront()
        surface.animateAlpha(to: 1, duration: CursorBadgeTiming.fadeIn) {
            [weak self, weak surface] in
            guard let self, let surface, self.generation == current else { return }
            self.scheduler(CursorBadgeTiming.dwell) { [weak self, weak surface] in
                guard let self, let surface, self.generation == current else { return }
                surface.animateAlpha(to: 0, duration: CursorBadgeTiming.fadeOut) {
                    [weak self, weak surface] in
                    guard let self, let surface, self.generation == current else { return }
                    surface.orderOut()
                }
            }
        }
    }

    func hide() {
        generation &+= 1
        surface?.orderOut()
    }

    private func currentSurface() -> CursorBadgeSurface {
        if let surface { return surface }
        let created = makeSurface()
        surface = created
        return created
    }
}

/// 触觉反馈；测试可注入 performer。
enum Haptic {
    static var performer: (() -> Void)?

    /// macOS 没有公开的 light pattern；`.alignment` 是系统提供的最轻反馈。
    static func light() {
        if let performer {
            performer()
            return
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment,
                                                         performanceTime: .default)
    }
}
