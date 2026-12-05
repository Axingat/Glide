import AppKit

/// 自定义触发键窗口。只负责 AppKit 呈现。
final class CaptureWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var resultLabel: NSTextField?
    private var confirmButton: NSButton?
    private var onConfirm: (() -> Void)?
    private var onCancel: (() -> Void)?

    var isOpen: Bool { window != nil }

    func show(initialStatus: String,
              onConfirm: @escaping () -> Void,
              onCancel: @escaping () -> Void) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        self.onConfirm = onConfirm
        self.onCancel = onCancel

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 190),
                              styleMask: [.titled, .closable],
                              backing: .buffered,
                              defer: false)
        window.title = "Glide — 自定义触发键"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 190))
        let prompt = NSTextField(labelWithString: CustomTriggerWindowText.prompt)
        prompt.frame = NSRect(x: 24, y: 148, width: 352, height: 20)
        prompt.font = .systemFont(ofSize: 14, weight: .medium)
        content.addSubview(prompt)

        let subtitle = NSTextField(labelWithString: CustomTriggerWindowText.subtitle)
        subtitle.frame = NSRect(x: 24, y: 124, width: 352, height: 18)
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        content.addSubview(subtitle)

        let result = NSTextField(labelWithString: initialStatus)
        result.frame = NSRect(x: 24, y: 88, width: 352, height: 20)
        result.textColor = .secondaryLabelColor
        content.addSubview(result)
        resultLabel = result

        let confirm = NSButton(title: CustomTriggerWindowText.confirmTitle,
                               target: self,
                               action: #selector(confirmPressed))
        confirm.frame = NSRect(x: 178, y: 24, width: 104, height: 30)
        confirm.keyEquivalent = "\r"
        confirm.isEnabled = false
        content.addSubview(confirm)
        confirmButton = confirm

        let cancel = NSButton(title: CustomTriggerWindowText.cancelTitle,
                              target: self,
                              action: #selector(cancelPressed))
        cancel.frame = NSRect(x: 290, y: 24, width: 96, height: 30)
        cancel.keyEquivalent = "\u{1b}"
        content.addSubview(cancel)

        window.contentView = content
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func update(status: String, confirmEnabled: Bool) {
        resultLabel?.stringValue = status
        confirmButton?.isEnabled = confirmEnabled
    }

    func containsScreenPoint(_ point: CGPoint) -> Bool {
        window?.frame.contains(point) ?? false
    }

    func bringToFront() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        guard let window else { return }
        self.window = nil
        resultLabel = nil
        confirmButton = nil
        onConfirm = nil
        onCancel = nil
        window.delegate = nil
        window.close()
    }

    @objc private func confirmPressed() {
        onConfirm?()
    }

    @objc private func cancelPressed() {
        if let onCancel { onCancel() } else { close() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let onCancel { onCancel() } else { close() }
        return false
    }
}
