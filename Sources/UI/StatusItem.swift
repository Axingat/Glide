import AppKit

final class StatusItemController {
    let item: NSStatusItem

    init() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            if let image = NSImage(systemSymbolName: "computermouse.fill",
                                   accessibilityDescription: "Wheel Inertia") {
                image.isTemplate = true
                button.image = image
                button.imagePosition = .imageOnly
            } else {
                button.title = "WI"
            }
            button.toolTip = "Wheel Inertia"
        }
    }

    var toolTip: String? {
        get { item.button?.toolTip }
        set { item.button?.toolTip = newValue }
    }
}
