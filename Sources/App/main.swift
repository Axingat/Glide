import Foundation
import AppKit
if DebugPan.enabled {
    DebugPan.start()
}

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
_ = application.setActivationPolicy(.accessory)
application.run()
