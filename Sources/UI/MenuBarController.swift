import AppKit

/// 状态栏与菜单容器；菜单内容由 AppDelegate/菜单控制器填充。
final class MenuBarController {
    private let statusItem = StatusItemController()
    let menu = NSMenu()

    init(delegate: NSMenuDelegate?) {
        menu.delegate = delegate
        statusItem.item.menu = menu
    }

    var toolTip: String? {
        get { statusItem.toolTip }
        set { statusItem.toolTip = newValue }
    }

    func flash(_ kind: FlashKind, for duration: TimeInterval) {
        statusItem.flash(kind, for: duration)
    }
}
