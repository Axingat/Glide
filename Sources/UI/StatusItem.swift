import AppKit

enum StatusIcon {
    /// 首选 magicmouse，取不到时依次回退。
    static let symbolNames = ["magicmouse", "computermouse", "computermouse.fill"]

    static func image() -> NSImage? {
        for name in symbolNames {
            guard let image = NSImage(systemSymbolName: name,
                                      accessibilityDescription: "Glide") else {
                continue
            }
            image.isTemplate = true
            return image
        }
        return nil
    }
}

final class StatusItemController {
    let item: NSStatusItem

    init() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            if let image = StatusIcon.image() {
                button.image = image
                button.imagePosition = .imageOnly
            } else {
                button.title = "WI"
            }
            button.toolTip = "Glide"
        }
    }

    var toolTip: String? {
        get { item.button?.toolTip }
        set { item.button?.toolTip = newValue }
    }
}
